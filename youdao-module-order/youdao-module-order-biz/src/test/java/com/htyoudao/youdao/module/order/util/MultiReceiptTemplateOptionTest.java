package com.htyoudao.youdao.module.order.util;

import com.htyoudao.youdao.module.order.controller.print.VO.PrintConfigVO;
import com.htyoudao.youdao.module.order.dal.dataobject.order.BzOrderDO;
import com.htyoudao.youdao.module.order.dal.dataobject.order.ReceiptOption;
import org.junit.jupiter.api.Test;
import java.math.BigDecimal;
import java.util.List;
import static org.junit.jupiter.api.Assertions.*;

class MultiReceiptTemplateOptionTest {
    @Test
    void printsOptionsUnderTheirOwnerAndKeepsKitchenPricesHidden() {
        var product = new MultiReceiptTemplate.ReceiptProduct();
        product.setGoodsName("套餐");
        product.setGoodsNum(1);
        product.setIsSingle(0);
        product.setGoodsShowPrice(BigDecimal.TEN);
        product.addDetail("-汉堡*1", null);
        var flavor = new ReceiptOption();
        flavor.setDetailType(2);
        flavor.setCondimentName("甘梅味");
        var topping = new ReceiptOption();
        topping.setDetailType(1);
        topping.setCondimentName("芝士片");
        topping.setCondimentNumber(1);
        topping.setTotalNumber(3);
        topping.setCondimentPrice(new BigDecimal("9.00"));
        assertTrue(product.addOptions(List.of(topping, flavor), "-"));
        product.addDetail("-可乐*1", null);
        var config = new PrintConfigVO();
        String store = MultiReceiptTemplate.buildProductListFe(1, List.of(product), 1, config);
        for (String line : List.of("-汉堡", "-[属性]甘梅味", "-[加料]芝士片*3", "9.00", "-可乐")) {
            assertTrue(store.contains(line), store);
            store = store.substring(store.indexOf(line) + line.length());
        }
        String kitchen = MultiReceiptTemplate.buildProductListFe(2, List.of(product), 2, config);
        assertTrue(kitchen.contains("-[加料]芝士片*3"));
        assertFalse(kitchen.contains("9.00"));
    }

    @Test
    void groupsActivitiesAndCouponButOmitsEmptyDiscountSections() {
        var order = new BzOrderDO();
        order.setOrderType(0);
        for (boolean large : List.of(false, true)) {
            order.setActivityDiscountAmount(BigDecimal.ZERO);
            assertFalse(template(order, large, false).contains("优惠信息"));
            order.setActivityDiscountAmount(BigDecimal.TEN);
            String receipt = template(order, large, true);
            assertTrue(receipt.contains("优惠信息\n--------------------------------\n${activityInfos}"));
            assertTrue(receipt.contains("-${coupon}"));
        }
    }

    private String template(BzOrderDO order, boolean large, boolean activity) {
        return MultiReceiptTemplate.getTemplate(1, false, false, false, false, large, activity, 0, order, false);
    }
}
