package com.htyoudao.youdao.module.promotion.api.activityjk.DTO;

import com.htyoudao.youdao.module.promotion.api.enums.activity.OrderProductScopeEnum;
import io.swagger.v3.oas.annotations.media.Schema;
import lombok.Data;

import java.io.Serial;
import java.math.BigDecimal;
import java.util.List;

/**
 * 下单校验集卡活动请求参数
 */
@Data
@Schema(description = "下单校验集卡活动请求参数")
public class ActivityJkOrderReqDTO implements java.io.Serializable{

    @Serial
    private static final long serialVersionUID = -2794158164266381483L;

    @Schema(description = "门店ID")
    private Long storeId;

    @Schema(description = "用户ID")
    private Long memberId;

    @Schema(description = "订单号，用于抽奖下单任务重复通知去重")
    private String orderSn;

    @Schema(description = "下单商品ID集合")
    private List<Long> commodityIds;

    @Schema(description = "实际购买商品ID，不含赠品，供不可用商品判断")
    private List<Long> purchasedCommodityIds;

    @Schema(description = "下单品类型 1单品， 2套餐， 3混合")
    private Integer orderProductType;

    @Schema(description = "下单实付金额")
    private BigDecimal paymentAmount;

    /** 老版本订单未传实购列表时沿用原商品集合。 */
    public boolean matchesProducts(Integer scope, List<Long> configuredIds) {
        List<Long> ids = OrderProductScopeEnum.EXCLUDED.getCode().equals(scope) && purchasedCommodityIds != null
                ? purchasedCommodityIds : commodityIds;
        return OrderProductScopeEnum.matches(scope, configuredIds, ids);
    }
}
