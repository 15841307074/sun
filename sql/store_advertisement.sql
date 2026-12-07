CREATE TABLE IF NOT EXISTS system_store_advertisement (
    id BIGINT NOT NULL AUTO_INCREMENT COMMENT '广告编号',
    business_id BIGINT NOT NULL COMMENT '项目编号',
    name VARCHAR(20) NOT NULL COMMENT '广告名称',
    image_url VARCHAR(1024) NOT NULL COMMENT '图片地址',
    type TINYINT UNSIGNED NOT NULL COMMENT '图片类型：0 普通广告图，1 扫码点餐',
    scope TINYINT UNSIGNED NOT NULL COMMENT '适用范围：0 全部门店，1 指定门店',
    default_flag TINYINT(1) NOT NULL DEFAULT 0 COMMENT '默认标记：0 自定义图，1 系统默认图',
    publish_status TINYINT UNSIGNED NOT NULL DEFAULT 0 COMMENT '发布状态：0 待发布，1 已发布',
    last_published_at DATETIME(6) DEFAULT NULL COMMENT '最后发布时间',
    default_business_id BIGINT GENERATED ALWAYS AS
        (CASE WHEN default_flag = 1 THEN business_id ELSE NULL END) STORED COMMENT '默认图唯一项目键',
    creator VARCHAR(64) NOT NULL DEFAULT '' COMMENT '创建人',
    create_time DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建时间',
    updater VARCHAR(64) NOT NULL DEFAULT '' COMMENT '更新人',
    update_time DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '更新时间',
    deleted BIT(1) NOT NULL DEFAULT b'0' COMMENT '逻辑删除',
    PRIMARY KEY (id),
    UNIQUE KEY uk_store_ad_default (default_business_id),
    KEY idx_store_ad_latest (business_id, default_flag, deleted, publish_status, last_published_at, id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='门店广告图配置';

CREATE TABLE IF NOT EXISTS system_store_advertisement_store (
    id BIGINT NOT NULL AUTO_INCREMENT COMMENT '关系编号',
    business_id BIGINT NOT NULL COMMENT '项目编号',
    ad_id BIGINT NOT NULL COMMENT '广告编号',
    store_id BIGINT NOT NULL COMMENT '门店编号',
    creator VARCHAR(64) NOT NULL DEFAULT '' COMMENT '创建人',
    create_time DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建时间',
    updater VARCHAR(64) NOT NULL DEFAULT '' COMMENT '更新人',
    update_time DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '更新时间',
    deleted BIT(1) NOT NULL DEFAULT b'0' COMMENT '逻辑删除',
    PRIMARY KEY (id),
    UNIQUE KEY uk_store_ad_relation (business_id, ad_id, store_id),
    KEY idx_store_ad_relation_store (business_id, store_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='门店广告适用门店';

CREATE TABLE IF NOT EXISTS system_store_advertisement_refresh (
    id BIGINT NOT NULL AUTO_INCREMENT COMMENT '刷新版本',
    business_id BIGINT NOT NULL COMMENT '项目编号',
    all_stores TINYINT(1) NOT NULL COMMENT '刷新范围：0 指定门店，1 全部门店',
    store_ids MEDIUMTEXT DEFAULT NULL COMMENT '指定门店编号列表',
    cursor_store_id BIGINT NOT NULL DEFAULT 0 COMMENT '最后一个已刷新门店编号',
    status TINYINT UNSIGNED NOT NULL COMMENT '刷新状态：0 待刷新，1 重试中，2 已完成',
    attempts INT NOT NULL DEFAULT 0 COMMENT '当前批次失败次数',
    next_at DATETIME NOT NULL COMMENT '下次执行时间',
    creator VARCHAR(64) NOT NULL DEFAULT '' COMMENT '创建人',
    create_time DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建时间',
    updater VARCHAR(64) NOT NULL DEFAULT '' COMMENT '更新人',
    update_time DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '更新时间',
    deleted BIT(1) NOT NULL DEFAULT b'0' COMMENT '逻辑删除',
    PRIMARY KEY (id),
    KEY idx_store_ad_refresh_due (deleted, status, next_at, id),
    KEY idx_store_ad_refresh_version (business_id, id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='门店广告缓存刷新任务';

-- 为每个启用的项目设置已确认的默认图片地址后执行下列初始化语句。
-- SET @store_ad_business_id = 10;
-- SET @store_ad_default_image = '替换为已上传的默认图片地址';
-- INSERT INTO system_store_advertisement
--   (business_id, name, image_url, type, scope, default_flag, publish_status, last_published_at)
-- VALUES (@store_ad_business_id, '系统默认广告图', @store_ad_default_image, 0, 0, 1, 1, NOW(6))
-- ON DUPLICATE KEY UPDATE id = id;
