package com.htyoudao.youdao.module.promotion.api.enums.activity;

import java.util.Collection;

import static com.htyoudao.youdao.framework.common.exception.util.ServiceExceptionUtil.invalidParamException;

/**
 * 活动下单商品枚举（place_order_type=2 按商品限制时生效）
 */
public enum MzPlaceOrderProductEnum {

    ALL(1, "全部商品"),
    SPECIFIED(2, "指定商品"),
    EXCLUDED(3, "不可用商品");

    private final int code;
    private final String description;

    MzPlaceOrderProductEnum(int code, String description) {
        this.code = code;
        this.description = description;
    }

    public int getCode() {
        return code;
    }

    public String getDescription() {
        return description;
    }

    /** 指定商品和不可用商品共用活动商品清单。 */
    public static boolean requiresCommodityList(Integer code) {
        return code != null && (code == SPECIFIED.code || code == EXCLUDED.code);
    }

    /** 兼容旧活动，未传下单类型时仅对不可用商品加载清单。 */
    public static boolean requiresCommodityList(Integer orderType, Integer scope) {
        if (orderType == null) {
            return isExcluded(scope);
        }
        return orderType == MzPlaceOrderTypeEnum.BY_PRODUCT.getCode() && requiresCommodityList(scope);
    }

    /** 判断是否按不可用商品限制。 */
    public static boolean isExcluded(Integer scope) {
        return scope != null && scope == EXCLUDED.code;
    }

    /** 按商品限制时校验不可用商品清单。 */
    public static void validateExcluded(Integer orderType, Integer scope, Collection<Long> configuredIds) {
        if (!isExcluded(scope) || (orderType != null && orderType == MzPlaceOrderTypeEnum.BY_CATEGORY.getCode())) {
            return;
        }
        if (configuredIds == null || configuredIds.isEmpty() || configuredIds.stream().anyMatch(id -> id == null || id <= 0)) {
            throw invalidParamException("请选择不可用商品");
        }
    }

    /** 下单任务中任一商品符合范围即可，限制商品时缺少清单则不通过。 */
    public static boolean matches(Integer scope, Collection<Long> configuredIds, Collection<Long> orderIds) {
        if (!requiresCommodityList(scope)) {
            return true;
        }
        if (configuredIds == null || configuredIds.isEmpty() || orderIds == null || orderIds.isEmpty()) {
            return false;
        }
        if (isExcluded(scope)) {
            return configuredIds.stream().anyMatch(id -> id != null && id > 0)
                    && orderIds.stream().anyMatch(id -> id != null && id > 0 && !configuredIds.contains(id));
        }
        return orderIds.stream().anyMatch(configuredIds::contains);
    }

    public static MzPlaceOrderProductEnum of(int code) {
        for (MzPlaceOrderProductEnum type : values()) {
            if (type.code == code) {
                return type;
            }
        }
        throw new IllegalArgumentException("未知的下单商品类型: " + code);
    }
}
