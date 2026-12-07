package com.htyoudao.youdao.module.system.controller.admin.store.vo.advertisement;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Positive;
import jakarta.validation.constraints.Size;
import lombok.Data;

import java.util.Set;

/** 门店广告图保存参数。 */
@Data
public class StoreAdvertisementSaveReqVO {
    @Positive
    private Long id;
    @Size(max = 20)
    private String name;
    @NotBlank
    @Size(max = 1024)
    private String imageUrl;
    @Schema(description = "0 普通广告图，1 扫码点餐")
    @Min(0)
    @Max(1)
    private Integer type;
    @Schema(description = "0 全部门店，1 指定门店")
    @Min(0)
    @Max(1)
    private Integer scope;
    @Size(max = 10000)
    private Set<@NotNull @Positive Long> storeIds;
}
