package com.example.feed.repository;

import com.example.feed.domain.FanoutBackfillStatus;
import com.example.feed.domain.FanoutMode;
import com.example.feed.repository.FanoutBackfillJobRepository.FanoutBackfillJob;
import com.example.feed.support.IntegrationContainers;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.BeforeEach;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.jdbc.AutoConfigureTestDatabase;
import org.springframework.boot.test.autoconfigure.jdbc.JdbcTest;
import org.springframework.context.annotation.Import;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

@JdbcTest
@AutoConfigureTestDatabase(replace = AutoConfigureTestDatabase.Replace.NONE)
@Import(FanoutBackfillJobRepository.class)
@Transactional(propagation = Propagation.NOT_SUPPORTED)
class FanoutBackfillJobRepositoryIntegrationTest {
    @DynamicPropertySource
    static void mysql(DynamicPropertyRegistry registry) {
        IntegrationContainers.registerMySql(registry);
    }

    @Autowired
    FanoutBackfillJobRepository jobs;
    @Autowired
    JdbcClient jdbc;

    @BeforeEach
    void clearBackfillFixtures() {
        jdbc.sql("DELETE FROM fanout_policy_change_audit").update();
        jdbc.sql("DELETE FROM fanout_backfill_jobs").update();
    }

    @Test
    void taskCanBeClaimedCheckpointedAndCompleted() {
        long authorId = createUser();

        var created = jobs.create(UUID.randomUUID().toString(), authorId, FanoutMode.PUSH,
                FanoutMode.PULL, "integration test", null, 2, authorId);
        assertThat(created.status()).isEqualTo(FanoutBackfillStatus.PENDING);

        String firstLease = UUID.randomUUID().toString();
        var claimed = jobs.claimNext("integration-worker", firstLease,
                Instant.now().plus(Duration.ofMinutes(5))).orElseThrow();
        Instant cursor = Instant.parse("2026-08-16T00:00:00Z");
        jobs.completeBatch(claimed.id(), "integration-worker", firstLease, 1, 0,
                cursor, "post-1", false);

        var checkpointed = jobs.find(claimed.id()).orElseThrow();
        assertThat(checkpointed.status()).isEqualTo(FanoutBackfillStatus.PENDING);
        assertThat(checkpointed.processedPosts()).isEqualTo(1);
        assertThat(checkpointed.lastPostId()).isEqualTo("post-1");

        String secondLease = UUID.randomUUID().toString();
        var claimedAgain = jobs.claimNext("integration-worker", secondLease,
                Instant.now().plus(Duration.ofMinutes(5))).orElseThrow();
        jobs.completeBatch(claimedAgain.id(), "integration-worker", secondLease, 1, 0,
                cursor.minusSeconds(1), "post-0", true);
        assertThat(jobs.find(claimed.id()).orElseThrow().status())
                .isEqualTo(FanoutBackfillStatus.COMPLETED);
    }

    @Test
    void twoInstancesClaimOneTaskExactlyOnce() throws Exception {
        long authorId = createUser();
        String jobId = createJob(authorId, 1);
        Instant expiresAt = Instant.now().plus(Duration.ofMinutes(5));
        CountDownLatch ready = new CountDownLatch(2);
        CountDownLatch start = new CountDownLatch(1);
        try (var executor = Executors.newFixedThreadPool(2)) {
            var first = executor.submit(() -> claimAfterSignal("worker-a", "lease-a",
                    expiresAt, ready, start));
            var second = executor.submit(() -> claimAfterSignal("worker-b", "lease-b",
                    expiresAt, ready, start));
            assertThat(ready.await(5, TimeUnit.SECONDS)).isTrue();
            start.countDown();

            var results = List.of(first.get(10, TimeUnit.SECONDS),
                    second.get(10, TimeUnit.SECONDS));
            assertThat(results.stream().filter(Optional::isPresent)).hasSize(1);
            assertThat(results.stream().flatMap(Optional::stream).map(FanoutBackfillJob::id))
                    .containsExactly(jobId);
        }
    }

    @Test
    void multipleInstancesClaimDifferentTasksWithoutDuplicates() throws Exception {
        for (int index = 0; index < 6; index++) {
            createJob(createUser(), 1);
        }
        CountDownLatch ready = new CountDownLatch(6);
        CountDownLatch start = new CountDownLatch(1);
        try (var executor = Executors.newFixedThreadPool(6)) {
            var futures = new ArrayList<java.util.concurrent.Future<Optional<FanoutBackfillJob>>>();
            for (int index = 0; index < 6; index++) {
                String worker = "worker-" + index;
                String lease = "lease-" + index;
                futures.add(executor.submit(() -> claimAfterSignal(worker, lease,
                        Instant.now().plusSeconds(60), ready, start)));
            }
            assertThat(ready.await(5, TimeUnit.SECONDS)).isTrue();
            start.countDown();
            var claimedIds = new ArrayList<String>();
            for (var future : futures) {
                claimedIds.add(future.get(10, TimeUnit.SECONDS).orElseThrow().id());
            }
            assertThat(claimedIds).hasSize(6).doesNotHaveDuplicates();
        }
    }

    @Test
    void expiredLeaseIsRecoveredAndStaleOwnerCannotWrite() {
        long authorId = createUser();
        String jobId = createJob(authorId, 2);
        Instant cursor = Instant.parse("2026-08-16T00:00:00Z");
        Instant now = Instant.now();

        jobs.claimNext("worker-a", "lease-a1", now.plusSeconds(60)).orElseThrow();
        jobs.completeBatch(jobId, "worker-a", "lease-a1", 1, 0,
                cursor, "post-1", false);
        jobs.claimNext("worker-a", "lease-a2", now.minusSeconds(1)).orElseThrow();

        assertThat(jobs.recoverExpired(now)).isEqualTo(1);
        var recovered = jobs.claimNext("worker-b", "lease-b", now.plusSeconds(60)).orElseThrow();
        assertThat(recovered.processedPosts()).isEqualTo(1);
        assertThat(recovered.lastPostId()).isEqualTo("post-1");
        assertThat(recovered.recoveryCount()).isEqualTo(1);
        assertThatThrownBy(() -> jobs.completeBatch(jobId, "worker-a", "lease-a2", 1, 0,
                cursor.minusSeconds(1), "post-0", true))
                .isInstanceOf(IllegalStateException.class);
        assertThat(jobs.markFailed(jobId, "worker-a", "lease-a2", "late failure")).isFalse();

        jobs.completeBatch(jobId, "worker-b", "lease-b", 1, 0,
                cursor.minusSeconds(1), "post-0", true);
        assertThat(jobs.find(jobId).orElseThrow().status()).isEqualTo(FanoutBackfillStatus.COMPLETED);
    }

    @Test
    void concurrentRecoveryOnlyRecoversExpiredRunningLeaseOnce() throws Exception {
        long authorId = createUser();
        createJob(authorId, 1);
        Instant now = Instant.now();
        jobs.claimNext("dead-worker", "expired-lease", now.minusSeconds(1)).orElseThrow();

        CountDownLatch start = new CountDownLatch(1);
        try (var executor = Executors.newFixedThreadPool(2)) {
            var first = executor.submit(() -> recoverAfterSignal(now, start));
            var second = executor.submit(() -> recoverAfterSignal(now, start));
            start.countDown();
            assertThat(first.get(10, TimeUnit.SECONDS) + second.get(10, TimeUnit.SECONDS)).isEqualTo(1);
        }
        var recovered = jobs.findRecent(authorId, null, 1).getFirst();
        assertThat(recovered.status()).isEqualTo(FanoutBackfillStatus.PENDING);
        assertThat(recovered.recoveryCount()).isEqualTo(1);
    }

    @Test
    void activeLeaseAndTerminalTasksAreNotRecovered() {
        Instant now = Instant.now();
        long activeAuthor = createUser();
        createJob(activeAuthor, 1);
        jobs.claimNext("worker-a", "active-lease", now.plusSeconds(60)).orElseThrow();

        long completedAuthor = createUser();
        createJob(completedAuthor, 0);

        assertThat(jobs.recoverExpired(now)).isZero();
        assertThat(jobs.findRecent(activeAuthor, null, 1).getFirst().status())
                .isEqualTo(FanoutBackfillStatus.RUNNING);
        assertThat(jobs.findRecent(completedAuthor, null, 1).getFirst().status())
                .isEqualTo(FanoutBackfillStatus.COMPLETED);
    }

    @Test
    void pauseAndCancelInvalidateExistingLease() {
        Instant now = Instant.now();
        long pausedAuthor = createUser();
        String pausedJob = createJob(pausedAuthor, 1);
        jobs.claimNext("worker-a", "paused-lease", now.plusSeconds(60)).orElseThrow();
        assertThat(jobs.pause(pausedJob)).isTrue();
        assertThatThrownBy(() -> jobs.completeWithoutMoreCandidates(
                pausedJob, "worker-a", "paused-lease"))
                .isInstanceOf(IllegalStateException.class);

        long cancelledAuthor = createUser();
        String cancelledJob = createJob(cancelledAuthor, 1);
        jobs.claimNext("worker-b", "cancelled-lease", now.plusSeconds(60)).orElseThrow();
        assertThat(jobs.cancel(cancelledJob)).isTrue();
        assertThat(jobs.markFailed(cancelledJob, "worker-b", "cancelled-lease", "late"))
                .isFalse();

        assertThat(jobs.recoverExpired(now.plusSeconds(120))).isZero();
        assertThat(jobs.find(pausedJob).orElseThrow().status())
                .isEqualTo(FanoutBackfillStatus.PAUSED);
        assertThat(jobs.find(cancelledJob).orElseThrow().status())
                .isEqualTo(FanoutBackfillStatus.CANCELLED);
    }

    private Optional<FanoutBackfillJob> claimAfterSignal(
            String worker, String lease, Instant expiresAt,
            CountDownLatch ready, CountDownLatch start) throws InterruptedException {
        ready.countDown();
        if (!start.await(5, TimeUnit.SECONDS)) {
            throw new IllegalStateException("claim test did not start");
        }
        for (int attempt = 0; attempt < 20; attempt++) {
            var claimed = jobs.claimNext(worker, lease, expiresAt);
            if (claimed.isPresent()) {
                return claimed;
            }
            Thread.sleep(10);
        }
        return Optional.empty();
    }

    private int recoverAfterSignal(Instant now, CountDownLatch start) throws InterruptedException {
        if (!start.await(5, TimeUnit.SECONDS)) {
            throw new IllegalStateException("recovery test did not start");
        }
        return jobs.recoverExpired(now);
    }

    private long createUser() {
        String username = "bf_" + UUID.randomUUID().toString().replace("-", "").substring(0, 20);
        jdbc.sql("""
                INSERT INTO users(username, nickname, password_hash)
                VALUES (:username, 'Backfill Test', 'not-used')
                """).param("username", username).update();
        return jdbc.sql("SELECT id FROM users WHERE username = :username")
                .param("username", username).query(Long.class).single();
    }

    private String createJob(long authorId, long totalPosts) {
        String id = UUID.randomUUID().toString();
        jobs.create(id, authorId, FanoutMode.PUSH, FanoutMode.PULL,
                "integration test", null, totalPosts, null);
        return id;
    }
}
