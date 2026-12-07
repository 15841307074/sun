package com.htyoudao.youdao.module.system.controller.admin.store.vo.advertisement;

import com.fasterxml.jackson.databind.annotation.JsonSerialize;
import com.fasterxml.jackson.databind.ser.std.ToStringSerializer;
import io.swagger.v3.oas.annotations.media.Schema;

import java.time.LocalDateTime;
import java.util.List;

/** 门店广告图后台响应。 */
public record StoreAdvertisementRespVO(@JsonSerialize(using = ToStringSerializer.class) Long id,
        String name, String imageUrl, @Schema(description = "0 全部门店，1 指定门店") int scope,
        @Schema(description = "0 普通广告图，1 扫码点餐") int type,
        @Schema(description = "0 自定义图，1 系统默认图") int defaultFlag,
        @Schema(description = "0 待发布，1 已发布") int publishStatus,
        LocalDateTime lastPublishedAt, long storeCount, List<String> storeIds,
        boolean canEdit, boolean canDelete, boolean canPublish) {

    /** 已保存的状态和需要跟踪的缓存版本。 */
    public record Change(@Schema(description = "0 待发布，1 已发布，2 已删除") int publishStatus,
                         LocalDateTime lastPublishedAt, String refreshVersion) {}
}
