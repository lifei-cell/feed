package com.example.feed.repository;

import com.example.feed.domain.FanoutBackfillStatus;
import com.example.feed.domain.FanoutMode;
import com.example.feed.repository.FanoutBackfillJobRepository.FanoutBackfillJob;
import com.fasterxml.jackson.databind.json.JsonMapper;
import org.junit.jupiter.api.Test;

import java.time.Instant;

import static org.assertj.core.api.Assertions.assertThat;

class FanoutBackfillJobSerializationTest {

    @Test
    void adminRepresentationIncludesLeaseStateButNeverLeaseToken() throws Exception {
        Instant now = Instant.parse("2026-08-16T00:00:00Z");
        var job = new FanoutBackfillJob("job", 7, FanoutMode.PUSH, FanoutMode.PULL,
                FanoutBackfillStatus.RUNNING, "test", null, 10, 2, 0,
                now, "post", 0, 3, null, now, now, "worker-a", "secret-token",
                now.plusSeconds(300), 99L, now, now, null, now);

        var mapper = JsonMapper.builder().findAndAddModules().build();
        String json = mapper.writeValueAsString(job);
        var tree = mapper.readTree(json);

        assertThat(tree.get("recoveryCount").asInt()).isEqualTo(3);
        assertThat(tree.hasNonNull("leaseExpiresAt")).isTrue();
        assertThat(json).doesNotContain("leaseToken")
                .doesNotContain("secret-token");
    }
}
