package com.htyoudao.youdao.module.system.controller.app.store.vo;

import java.time.LocalDateTime;

/** 门店实际使用的广告图。 */
public record StoreAdvertisementEffectiveRespVO(String adId, String imageUrl, String type, String qrCodeUrl,
        LocalDateTime lastPublishedAt, boolean defaultFlag, String version) {}
