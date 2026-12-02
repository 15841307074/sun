package com.htyoudao.youdao.module.order.dal.dataobject.order;

import lombok.Data;
import java.math.BigDecimal;

/** 打印专用的订单选项快照，旧订单没有类型时沿用小料展示。 */
@Data
public class ReceiptOption {
    public static final int CONDIMENT = 1;
    public static final int FLAVOR = 2;
    private String commodityGoodsid;
    private Long orderProductSonId;
    private Integer detailType;
    private String condimentName;
    private Integer condimentNumber;
    private Integer totalNumber;
    private BigDecimal condimentPrice;
}
