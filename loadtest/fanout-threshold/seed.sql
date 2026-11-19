SET FOREIGN_KEY_CHECKS = 0;
TRUNCATE TABLE fanout_policy_change_audit;
TRUNCATE TABLE fanout_backfill_jobs;
TRUNCATE TABLE kafka_dead_letters;
TRUNCATE TABLE auth_refresh_tokens;
TRUNCATE TABLE auth_sessions;
TRUNCATE TABLE auth_verification_challenges;
TRUNCATE TABLE notifications;
TRUNCATE TABLE post_comments;
TRUNCATE TABLE post_likes;
TRUNCATE TABLE media_attachments;
TRUNCATE TABLE feed_inbox;
TRUNCATE TABLE post_acl;
TRUNCATE TABLE outbox_events;
TRUNCATE TABLE posts;
TRUNCATE TABLE feed_author_policy;
TRUNCATE TABLE friend_requests;
TRUNCATE TABLE blocks;
TRUNCATE TABLE friendships;
TRUNCATE TABLE users;
SET FOREIGN_KEY_CHECKS = 1;

SET SESSION cte_max_recursion_depth = 100000;
SET @background_posts = COALESCE(@background_posts, 40);

INSERT INTO users(id, username, nickname, password_hash, role)
VALUES (1, 'loadtest_author', 'Load Test Author', 'not-used', 'USER');

INSERT INTO users(id, username, nickname, password_hash, role)
WITH RECURSIVE sequence(n) AS (
    SELECT 1
    UNION ALL
    SELECT n + 1 FROM sequence WHERE n < @friend_count
)
SELECT n + 1, CONCAT('loadtest_reader_', n), CONCAT('Reader ', n), 'not-used', 'USER'
  FROM sequence;

INSERT INTO friendships(user_low, user_high, status)
SELECT 1, id, 'ACTIVE' FROM users WHERE id > 1;

INSERT INTO auth_sessions(id, user_id, expires_at)
SELECT CONCAT('00000000-0000-0000-0000-', LPAD(id, 12, '0')),
       id, CURRENT_TIMESTAMP(6) + INTERVAL 1 DAY
  FROM users;

INSERT INTO feed_author_policy(author_id, fanout_mode, policy_source, reason,
                               evaluated_friend_count, evaluated_at)
VALUES (1, @fanout_mode, 'MANUAL', 'fanout threshold benchmark',
        @friend_count, CURRENT_TIMESTAMP(6));

INSERT INTO posts(id, author_id, idempotency_key, request_fingerprint, content,
                  visibility, delivery_mode, status,
                  published_at, created_at, updated_at)
WITH RECURSIVE sequence(n) AS (
    SELECT 1
    UNION ALL
    SELECT n + 1 FROM sequence WHERE n < @background_posts
), background AS (
    SELECT n, CONCAT('00000000-0000-0000-1000-', LPAD(n, 12, '0')) AS id
      FROM sequence
)
SELECT id, 1, id, SHA2(CONCAT('benchmark:', id), 256),
       CONCAT('deterministic background post ', n), 'ALL_FRIENDS',
       @fanout_mode, 'ACTIVE',
       CURRENT_TIMESTAMP(6) - INTERVAL n SECOND,
       CURRENT_TIMESTAMP(6) - INTERVAL n SECOND,
       CURRENT_TIMESTAMP(6) - INTERVAL n SECOND
  FROM background;

INSERT INTO feed_inbox(owner_id, post_id, author_id, published_at)
SELECT u.id, p.id, p.author_id, p.published_at
  FROM users u
  JOIN posts p ON p.author_id = 1
 WHERE u.id > 1 AND @fanout_mode = 'PUSH';
