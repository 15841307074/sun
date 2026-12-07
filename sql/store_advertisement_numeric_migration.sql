-- 已按旧版建表的环境执行此脚本。停止旧实例后执行整份，再启动新版。
SET @store_ad_previous_sql_mode = @@SESSION.sql_mode;
SET SESSION sql_mode = CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''),
    IF(FIND_IN_SET('STRICT_ALL_TABLES', @@SESSION.sql_mode) = 0, 'STRICT_ALL_TABLES', NULL));

-- 先写入对应的数字文本，保留原更新时间。
UPDATE system_store_advertisement
SET type = CASE CAST(type AS CHAR) WHEN 'IMAGE' THEN '0' WHEN 'QR_ORDER' THEN '1' ELSE type END,
    scope = CASE CAST(scope AS CHAR) WHEN 'ALL' THEN '0' WHEN 'SELECTED' THEN '1' ELSE scope END,
    publish_status = CASE CAST(publish_status AS CHAR) WHEN 'DRAFT' THEN '0' WHEN 'PUBLISHED' THEN '1' ELSE publish_status END,
    update_time = update_time
WHERE CAST(type AS CHAR) IN ('IMAGE', 'QR_ORDER')
   OR CAST(scope AS CHAR) IN ('ALL', 'SELECTED')
   OR CAST(publish_status AS CHAR) IN ('DRAFT', 'PUBLISHED');

UPDATE system_store_advertisement_refresh
SET status = CASE CAST(status AS CHAR)
    WHEN 'PENDING' THEN '0' WHEN 'RETRYING' THEN '1' WHEN 'DONE' THEN '2' ELSE status END,
    update_time = update_time
WHERE CAST(status AS CHAR) IN ('PENDING', 'RETRYING', 'DONE');

-- 改列类型，保留现有数据和索引。
ALTER TABLE system_store_advertisement
    MODIFY COLUMN type TINYINT UNSIGNED NOT NULL COMMENT '图片类型：0 普通广告图，1 扫码点餐',
    MODIFY COLUMN scope TINYINT UNSIGNED NOT NULL COMMENT '适用范围：0 全部门店，1 指定门店',
    MODIFY COLUMN default_flag TINYINT(1) NOT NULL DEFAULT 0 COMMENT '默认标记：0 自定义图，1 系统默认图',
    MODIFY COLUMN publish_status TINYINT UNSIGNED NOT NULL DEFAULT 0 COMMENT '发布状态：0 待发布，1 已发布';

ALTER TABLE system_store_advertisement_refresh
    MODIFY COLUMN all_stores TINYINT(1) NOT NULL COMMENT '刷新范围：0 指定门店，1 全部门店',
    MODIFY COLUMN status TINYINT UNSIGNED NOT NULL COMMENT '刷新状态：0 待刷新，1 重试中，2 已完成';

SET SESSION sql_mode = @store_ad_previous_sql_mode;
