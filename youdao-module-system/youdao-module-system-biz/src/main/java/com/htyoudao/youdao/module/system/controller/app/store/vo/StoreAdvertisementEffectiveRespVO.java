package com.htyoudao.youdao.module.system.controller.app.store.vo;

import io.swagger.v3.oas.annotations.media.Schema;

import java.time.LocalDateTime;

/** 门店实际使用的广告图。 */
public record StoreAdvertisementEffectiveRespVO(String adId, String imageUrl,
        @Schema(description = "0 普通广告图，1 扫码点餐") int type, LocalDateTime lastPublishedAt,
        @Schema(description = "0 自定义图，1 系统默认图") int defaultFlag, String version) {}
