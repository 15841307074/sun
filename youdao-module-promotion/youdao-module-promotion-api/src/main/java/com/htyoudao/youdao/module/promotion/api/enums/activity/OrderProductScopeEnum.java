package com.htyoudao.youdao.module.promotion.api.enums.activity;

import lombok.Getter;
import lombok.RequiredArgsConstructor;

import java.util.Collection;

import static com.htyoudao.youdao.framework.common.exception.util.ServiceExceptionUtil.invalidParamException;

/** 营销活动下单任务的商品范围。 */
@Getter
@RequiredArgsConstructor
public enum OrderProductScopeEnum {

    ALL(1, "全部商品"),
    SPECIFIED(2, "指定商品"),
    EXCLUDED(3, "不可用商品");

    private final Integer code;
    private final String description;

    /** 指定商品和不可用商品共用活动商品关联表。 */
    public static boolean needsProducts(Integer scope) {
        return SPECIFIED.code.equals(scope) || EXCLUDED.code.equals(scope);
    }

    /** 兼容旧下单类型，未传类型时仅对新配置启用排除规则。 */
    public static boolean needsProducts(Integer orderType, Integer scope) {
        return Integer.valueOf(2).equals(orderType) && needsProducts(scope)
                || orderType == null && EXCLUDED.code.equals(scope);
    }

    /** 按商品限制时，不允许保存空的不可用商品列表。 */
    public static void validateExcluded(Integer orderType, Integer scope, Collection<Long> configuredIds) {
        if (!Integer.valueOf(1).equals(orderType) && EXCLUDED.code.equals(scope)
                && (configuredIds == null || configuredIds.isEmpty() || configuredIds.stream().anyMatch(id -> id == null || id <= 0))) {
            throw invalidParamException("请选择不可用商品");
        }
    }

    /** 订单中任一商品符合范围即可，缺少商品明细或关联配置时不发放任务奖励。 */
    public static boolean matches(Integer scope, Collection<Long> configuredIds, Collection<Long> orderIds) {
        if (!needsProducts(scope)) {
            return true;
        }
        if (configuredIds == null || configuredIds.isEmpty() || orderIds == null || orderIds.isEmpty()) {
            return false;
        }
        if (EXCLUDED.code.equals(scope)) {
            return configuredIds.stream().anyMatch(id -> id != null && id > 0)
                    && orderIds.stream().anyMatch(id -> id != null && id > 0 && !configuredIds.contains(id));
        }
        return orderIds.stream().anyMatch(configuredIds::contains);
    }
}
