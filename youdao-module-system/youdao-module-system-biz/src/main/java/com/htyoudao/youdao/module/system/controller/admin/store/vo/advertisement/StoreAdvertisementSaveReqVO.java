package com.htyoudao.youdao.module.system.controller.admin.store.vo.advertisement;

import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Positive;
import jakarta.validation.constraints.Size;
import lombok.Data;

import java.util.Set;

/** 门店广告图保存参数。 */
@Data
public class StoreAdvertisementSaveReqVO {
    public enum Type { IMAGE, QR_ORDER }
    public enum Scope { ALL, SELECTED }

    @Positive
    private Long id;
    @Size(max = 20)
    private String name;
    @NotBlank
    @Size(max = 1024)
    private String imageUrl;
    private Type type;
    private Scope scope;
    @Size(max = 10000)
    private Set<@NotNull @Positive Long> storeIds;
}
