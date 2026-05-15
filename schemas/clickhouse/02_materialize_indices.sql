-- Materialise the bloom indices once data is loaded into hot_logs_bloom.
-- Run AFTER the bulk ingest is complete; running it during ingest is
-- safe but increases write amplification.
ALTER TABLE bench.hot_logs_bloom MATERIALIZE INDEX idx_body_tokens;
ALTER TABLE bench.hot_logs_bloom MATERIALIZE INDEX idx_stack_tokens;
