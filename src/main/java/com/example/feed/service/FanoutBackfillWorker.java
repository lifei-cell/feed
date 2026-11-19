package com.example.feed.service;

import com.example.feed.repository.FanoutBackfillJobRepository;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

import java.time.Clock;
import java.time.Duration;
import java.util.UUID;

@Component
public class FanoutBackfillWorker {
    private final FanoutBackfillJobRepository jobs;
    private final FanoutBackfillBatchService batches;
    private final FanoutBackfillMetrics metrics;
    private final int batchSize;
    private final int maxBatchesPerRun;
    private final Duration processingTimeout;
    private final Clock clock;
    private final String instanceId;

    @Autowired
    public FanoutBackfillWorker(FanoutBackfillJobRepository jobs, FanoutBackfillBatchService batches,
                                FanoutBackfillMetrics metrics,
                                @Value("${feed.fanout.backfill.batch-size:500}") int batchSize,
                                @Value("${feed.fanout.backfill.max-batches-per-run:10}") int maxBatchesPerRun,
                                @Value("${feed.fanout.backfill.processing-timeout:5m}")
                                Duration processingTimeout,
                                @Value("${feed.instance-id:${HOSTNAME:local}}") String instanceId) {
        this(jobs, batches, metrics, batchSize, maxBatchesPerRun, processingTimeout,
                Clock.systemUTC(), "backfill:" + instanceId + ":" + UUID.randomUUID());
    }

    FanoutBackfillWorker(FanoutBackfillJobRepository jobs, FanoutBackfillBatchService batches,
                         FanoutBackfillMetrics metrics, int batchSize, int maxBatchesPerRun,
                         Duration processingTimeout, Clock clock, String instanceId) {
        if (batchSize < 1 || maxBatchesPerRun < 1) {
            throw new IllegalArgumentException("回填批次参数必须大于 0");
        }
        this.jobs = jobs;
        this.batches = batches;
        this.metrics = metrics;
        this.batchSize = batchSize;
        this.maxBatchesPerRun = maxBatchesPerRun;
        this.processingTimeout = processingTimeout;
        this.clock = clock;
        this.instanceId = instanceId;
    }

    @Scheduled(fixedDelayString = "${feed.fanout.backfill.delay-ms:1000}",
            initialDelayString = "${feed.fanout.backfill.initial-delay-ms:5000}")
    public void run() {
        metrics.recovered(jobs.recoverExpired(clock.instant()));
        for (int batch = 0; batch < maxBatchesPerRun; batch++) {
            String leaseToken = UUID.randomUUID().toString();
            var claimed = jobs.claimNext(instanceId, leaseToken,
                    clock.instant().plus(processingTimeout));
            if (claimed.isEmpty()) {
                metrics.claimMissed();
                return;
            }
            metrics.claimed();
            try {
                var result = metrics.recordBatch(() -> batches.processBatch(
                        claimed.get().id(), instanceId, leaseToken, batchSize));
                if (result.ignored()) {
                    metrics.ownershipLost();
                }
            } catch (RuntimeException exception) {
                if (!jobs.markFailed(claimed.get().id(), instanceId, leaseToken,
                        rootMessage(exception))) {
                    metrics.ownershipLost();
                }
            }
        }
    }

    private String rootMessage(RuntimeException exception) {
        Throwable current = exception;
        while (current.getCause() != null) {
            current = current.getCause();
        }
        return current.getClass().getSimpleName() + ": " + current.getMessage();
    }
}
