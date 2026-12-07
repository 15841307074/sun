package com.htyoudao.youdao.module.system.controller.admin.store.vo.advertisement;

import com.fasterxml.jackson.databind.annotation.JsonSerialize;
import com.fasterxml.jackson.databind.ser.std.ToStringSerializer;

import java.time.LocalDateTime;
import java.util.List;

/** 门店广告图后台响应。 */
public record StoreAdvertisementRespVO(@JsonSerialize(using = ToStringSerializer.class) Long id,
        String name, String imageUrl, String scope, String type, Boolean defaultFlag,
        String publishStatus, LocalDateTime lastPublishedAt, long storeCount, List<String> storeIds,
        boolean canEdit, boolean canDelete, boolean canPublish) {

    /** 已保存的状态和需要跟踪的缓存版本。 */
    public record Change(String publishStatus, LocalDateTime lastPublishedAt, String refreshVersion) {}
}
