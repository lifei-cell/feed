package com.example.feed.service;

import com.example.feed.domain.FanoutBackfillStatus;
import com.example.feed.domain.FanoutMode;
import com.example.feed.repository.FanoutBackfillJobRepository;
import com.example.feed.repository.FanoutBackfillJobRepository.FanoutBackfillJob;
import io.micrometer.core.instrument.simple.SimpleMeterRegistry;
import org.junit.jupiter.api.Test;

import java.time.Duration;
import java.time.Instant;
import java.time.Clock;
import java.time.ZoneOffset;
import java.util.Optional;

import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

class FanoutBackfillWorkerTest {
    private final FanoutBackfillJobRepository jobs = mock(FanoutBackfillJobRepository.class);
    private final FanoutBackfillBatchService batches = mock(FanoutBackfillBatchService.class);

    @Test
    void batchFailureMovesClaimedTaskToFailedForManualRetry() {
        FanoutBackfillJob job = job();
        when(jobs.claimNext(anyString(), anyString(), any(Instant.class))).thenReturn(Optional.of(job));
        when(batches.processBatch(eq("job"), eq("worker-a"), anyString(), eq(50)))
                .thenThrow(new IllegalStateException("database unavailable"));
        FanoutBackfillWorker worker = worker(1);

        worker.run();

        verify(jobs).recoverExpired(any(Instant.class));
        verify(jobs).markFailed(eq("job"), eq("worker-a"), anyString(),
                eq("IllegalStateException: database unavailable"));
    }

    @Test
    void noPendingTaskStopsWithoutCallingBatchProcessor() {
        when(jobs.claimNext(anyString(), anyString(), any(Instant.class))).thenReturn(Optional.empty());
        FanoutBackfillWorker worker = worker(3);

        worker.run();

        verify(jobs).recoverExpired(any(Instant.class));
        verify(jobs).claimNext(eq("worker-a"), anyString(), any(Instant.class));
    }

    private FanoutBackfillWorker worker(int maxBatches) {
        Instant now = Instant.parse("2026-08-16T00:00:00Z");
        return new FanoutBackfillWorker(jobs, batches,
                new FanoutBackfillMetrics(new SimpleMeterRegistry()), 50, maxBatches,
                Duration.ofMinutes(5), Clock.fixed(now, ZoneOffset.UTC), "worker-a");
    }

    private FanoutBackfillJob job() {
        Instant now = Instant.parse("2026-08-16T00:00:00Z");
        return new FanoutBackfillJob("job", 7, FanoutMode.PUSH, FanoutMode.PULL,
                FanoutBackfillStatus.RUNNING, null, null, 100, 0, 0,
                null, null, 0, 0, null, now, now, "worker-a", "lease-from-repository",
                now.plusSeconds(300), 99L,
                now, now, null, now);
    }
}
