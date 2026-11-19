ALTER TABLE fanout_backfill_jobs
    ADD COLUMN lease_token CHAR(36) NULL AFTER processor_id,
    ADD COLUMN lease_expires_at TIMESTAMP(6) NULL AFTER lease_token,
    ADD COLUMN recovery_count INT NOT NULL DEFAULT 0 AFTER failure_count,
    DROP INDEX idx_fanout_backfill_timeout,
    ADD INDEX idx_fanout_backfill_lease (status, lease_expires_at);

-- A running job from the previous schema has no lease to recover.
UPDATE fanout_backfill_jobs
   SET status = 'PENDING',
       processor_id = NULL,
       processing_started_at = NULL,
       available_at = CURRENT_TIMESTAMP(6)
 WHERE status = 'RUNNING' AND lease_token IS NULL;
