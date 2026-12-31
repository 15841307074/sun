-- 只读核对，项目 10，7 号分表。将 NULL 换成待查会员 ID，先运行前两段。
-- 第三段需要能同时读取会员库和营销库，分库时给 lottery_log、lottery_settings 加实际库名前缀。
SET @member_id = NULL;

-- 1. 取原始流水，不用截断后的活动 ID 猜测来源。
SELECT points_log_id, member_id, product_id, product_type, is_points_product,
       points_type, points_change, points_log_status, log_code, order_sn, create_time
FROM points_log_7
WHERE business_id=10 AND sharding_value=7 AND deleted=0 AND member_id=@member_id
  AND points_type=2 AND points_change>0
ORDER BY create_time, points_log_id;

-- 2. 仅假设所有正数消耗均为同额扣分，模拟改符号的影响。该假设不能作为修改依据。
-- 只有逐条核实实扣 20、查清差额并确认保留会员余额后，才可使用 candidate_job_param。
-- 复制到新版 pointsExpireArchiveJobHandler 的单次执行参数，多个会员一行一个。不要再执行改符号脚本。
-- 仍按常规窗口、分表、断点处理其他到期会员。任务会复核截止时间、可分配积分及修正后余额。
SELECT q.*,
       q.ledger_now-2*q.positive_spend AS simulated_ledger,
       q.member_integral-(q.ledger_now-2*q.positive_spend) AS simulated_gap,
       CASE WHEN q.positive_spend=20*q.eligible_count AND q.eligible_count>0
              AND LENGTH(q.log_ids)=q.id_chars+q.eligible_count-1
              AND q.member_integral>=q.ledger_now-2*q.positive_spend
            THEN CONCAT('legacy-debit:',q.member_id,':',
                 CAST(q.member_integral-q.ledger_now+2*q.positive_spend AS DECIMAL(38,0)),':',q.log_ids)
       END AS candidate_job_param
FROM (
    SELECT m.member_id, m.member_integral,
           COALESCE(SUM(p.points_change),0)
             + COALESCE(MAX(a.net_points-a.expired_without_log_points),0) AS ledger_now,
           SUM(CASE WHEN p.points_type=2 AND p.points_change>0 THEN p.points_change ELSE 0 END) AS positive_spend,
           SUM(CASE WHEN p.points_type=2 AND p.points_change=20 AND p.is_points_product=2
                     AND p.points_log_status=1 AND p.expire_settled_at IS NULL THEN 1 ELSE 0 END) AS eligible_count,
           SUM(CASE WHEN p.points_type=2 AND p.points_change>0 THEN LENGTH(CAST(p.points_log_id AS CHAR)) ELSE 0 END) AS id_chars,
           GROUP_CONCAT(CASE WHEN p.points_type=2 AND p.points_change>0 THEN p.points_log_id END
                        ORDER BY p.points_log_id) AS log_ids
    FROM wx_member_7 m
    LEFT JOIN points_log_7 p ON p.business_id=m.business_id AND p.member_id=m.member_id
         AND p.sharding_value=7 AND p.deleted=0 AND p.points_type<>4
    LEFT JOIN points_log_archive_7 a ON a.business_id=m.business_id AND a.member_id=m.member_id
    WHERE m.business_id=10 AND m.sharding_value=7 AND m.deleted=0 AND m.member_id=@member_id
    GROUP BY m.member_id, m.member_integral
) q;

-- 3. 关联同会员、同活动前后 5 秒的候选抽奖。保留未匹配和多匹配结果，勿重复计算同一抽奖。
-- 旧抽奖用请求 integral 扣余额、用设置 price 写流水。当前配置与时间匹配都不能证明实际扣分。
SELECT p.points_log_id, p.product_id, p.create_time AS points_time, p.points_change,
       l.id AS lottery_log_id, l.create_time AS draw_time, l.deleted AS draw_deleted,
       l.prize_type, l.prize_value, s.is_free AS current_is_free, s.price AS current_price
FROM points_log_7 p
LEFT JOIN lottery_log l ON l.business_id=p.business_id AND l.member_id=p.member_id
     AND l.lottery_id=p.product_id
     AND l.create_time BETWEEN TIMESTAMPADD(SECOND,-5,p.create_time) AND TIMESTAMPADD(SECOND,5,p.create_time)
LEFT JOIN lottery_settings s ON s.business_id=p.business_id AND s.id=p.product_id
WHERE p.business_id=10 AND p.sharding_value=7 AND p.deleted=0 AND p.member_id=@member_id
  AND p.points_type=2 AND p.points_change>0 AND p.is_points_product=2
ORDER BY p.create_time, p.points_log_id, l.create_time, l.id;
