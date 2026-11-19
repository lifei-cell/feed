package com.example.feed.service;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.DistributionSummary;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import org.springframework.stereotype.Component;

import java.util.function.Supplier;

@Component
public class FanoutBackfillMetrics {
    private final Counter claims;
    private final Counter claimMisses;
    private final Counter recoveries;
    private final Counter ownershipLost;
    private final Timer batchDuration;
    private final DistributionSummary processedRows;

    public FanoutBackfillMetrics(MeterRegistry registry) {
        claims = Counter.builder("feed.fanout.backfill.claims")
                .description("Backfill leases acquired").register(registry);
        claimMisses = Counter.builder("feed.fanout.backfill.claim.misses")
                .description("Backfill claim attempts with no unlocked task").register(registry);
        recoveries = Counter.builder("feed.fanout.backfill.recoveries")
                .description("Expired backfill leases recovered").register(registry);
        ownershipLost = Counter.builder("feed.fanout.backfill.ownership.lost")
                .description("Stale workers rejected by lease fencing").register(registry);
        batchDuration = Timer.builder("feed.fanout.backfill.batch.duration")
                .description("Backfill batch processing duration").publishPercentileHistogram()
                .register(registry);
        processedRows = DistributionSummary.builder("feed.fanout.backfill.batch.rows")
                .description("Posts processed by each backfill batch").register(registry);
    }

    public void claimed() {
        claims.increment();
    }

    public void claimMissed() {
        claimMisses.increment();
    }

    public void recovered(int count) {
        if (count > 0) {
            recoveries.increment(count);
        }
    }

    public void ownershipLost() {
        ownershipLost.increment();
    }

    public FanoutBackfillBatchService.BatchResult recordBatch(
            Supplier<FanoutBackfillBatchService.BatchResult> action) {
        var result = batchDuration.record(action);
        if (result != null) {
            processedRows.record(result.processedPosts());
        }
        return result;
    }
}
