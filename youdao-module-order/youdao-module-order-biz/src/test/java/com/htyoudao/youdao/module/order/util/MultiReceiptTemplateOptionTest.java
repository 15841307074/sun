package com.htyoudao.youdao.module.order.util;

import com.htyoudao.youdao.module.order.controller.admin.order.vo.BzOrderProductVO;
import com.htyoudao.youdao.module.order.controller.print.VO.PrintConfigVO;
import com.htyoudao.youdao.module.order.dal.dataobject.order.BzOrderDO;
import com.htyoudao.youdao.module.order.dal.dataobject.order.ReceiptOption;
import org.junit.jupiter.api.Test;
import com.htyoudao.youdao.module.system.api.store.dto.StoreDTO;
import com.htyoudao.youdao.module.order.util.feie.Order;
import com.htyoudao.youdao.module.order.util.feie.PrintUtil4;
import java.math.BigDecimal;
import java.util.List;
import java.time.LocalDateTime;
import static org.junit.jupiter.api.Assertions.*;

class MultiReceiptTemplateOptionTest {
    @Test
    void wrapsVariableWidthNamesWithoutSplittingTheQuantityOrShiftingTheAmount() {
        var charset = java.nio.charset.Charset.forName("GBK");
        for (boolean large : List.of(false, true)) {
            int scale = large ? 2 : 1;
            for (int length = 0; length <= 40; length++) {
                String name = "-[加料]" + "辣A".repeat(length) + "*123";
                for (String amount : List.of("0.50", "15.00", "1234.56")) {
                    var rows = List.<Order>of(new Order("套餐", "1", "89.90", false),
                            new PrintUtil4.ReceiptDetail("  " + name, amount, large));
                    String[] lines = PrintUtil4.getOrder(rows, 16, 2, 3, 6)
                            .replaceAll("\\$\\{[^}]+}", "").split("<BR>");
                    int amountEnd = lines[0].getBytes(charset).length / scale;
                    StringBuilder printedName = new StringBuilder();
                    for (int i = 1; i < lines.length; i++) {
                        String line = lines[i];
                        assertFalse(line.isBlank());
                        assertTrue(line.getBytes(charset).length <= 32 / scale, line);
                        if (i == lines.length - 1) {
                            assertTrue(line.endsWith(amount), line);
                            assertEquals(amountEnd, line.getBytes(charset).length, line);
                            line = line.substring(0, line.length() - amount.length()).stripTrailing();
                        }
                        if (!line.isEmpty()) {
                            assertTrue(line.startsWith("   "), line);
                            if (line.contains("*")) assertTrue(line.endsWith("*123"), line);
                            printedName.append(line.substring(3));
                        }
                    }
                    assertEquals(name, printedName.toString());
                }
            }
        }
    }

    @Test
    void addonOptionsKeepIndentAndAlignAmountsWithoutBlankLines() {
        for (boolean large : List.of(false, true)) {
            var rows = List.<Order>of(
                    new Order("套餐", "1", "31.50", false),
                    new PrintUtil4.ReceiptDetail("-【加价购】new盒子炸鸡*1", "2.50", large),
                    new PrintUtil4.ReceiptDetail("  -[属性]烧烤风味撒粉", "", large),
                    new PrintUtil4.ReceiptDetail("  -[属性]填错的撒粉", "", large),
                    new PrintUtil4.ReceiptDetail("  -[加料]菠萝*1", "1.50", large));
            String text = PrintUtil4.getOrder(rows, 16, 2, 3, 6).replaceAll("\\$\\{[^}]+}", "");
            int addonEnd = 0;
            int productEnd = 0;
            for (String line : text.split("<BR>")) {
                assertFalse(line.isBlank(), text);
                assertEquals(line.stripTrailing(), line, text);
                int width = line.getBytes(java.nio.charset.Charset.forName("GBK")).length;
                if (line.endsWith("31.50")) productEnd = width;
                else if (line.endsWith("2.50")) addonEnd = width;
                else if (line.endsWith("1.50")) assertEquals(addonEnd, width, text);
            }
            assertEquals(productEnd / (large ? 2 : 1), addonEnd, text);
            assertTrue(addonEnd > 0 && text.contains("1.50"), text);
            assertTrue(text.contains("<BR>   -[属性]"), text);
            assertTrue(text.contains("<BR>   -[加料]"), text);
        }
    }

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
    void printsDiscountSectionOnlyForActivityRowsAndKeepsTheCouponSeparate() {
        var order = new BzOrderDO();
        order.setOrderType(0);
        order.setOrderFrom(1);
        order.setCreateTime(LocalDateTime.of(2026, 12, 3, 10, 0));
        order.setPayAmount(new BigDecimal("19.00"));
        order.setGoodsAmount(new BigDecimal("38.00"));
        order.setOrderSn("TEST-RECEIPT");

        var activity = new BzOrderProductVO();
        activity.setGoodsName("买一送一(单规格商品)");
        activity.setGoodsNum(2);
        activity.setGoodsShowPrice(new BigDecimal("19.00"));
        activity.setActivityType(1);

        for (int printerType : List.of(1, 2)) {
            order.setActivityDiscountAmount(BigDecimal.ZERO);
            assertFalse(receipt(order, printerType, List.of()).contains("优惠信息"));
            String activityOnly = receipt(order, printerType, List.of(activity));
            assertFalse(activityOnly.contains("优惠券"), activityOnly);
            assertActivityBlock(activityOnly);

            order.setActivityDiscountAmount(new BigDecimal("5.00"));
            String couponOnly = receipt(order, printerType, List.of());
            assertFalse(couponOnly.contains("优惠信息"), couponOnly);
            assertTrue(couponOnly.contains("优惠券") && couponOnly.contains("-5.00"), couponOnly);

            String both = receipt(order, printerType, List.of(activity));
            assertActivityBlock(both);
            assertTrue(both.indexOf("优惠券") > both.indexOf("<BR>--------------------------------\n", both.indexOf("优惠信息")), both);
        }
    }

    @Test
    void alignsProductsSubtotalAndDiscountsAcrossFontSizes() {
        var order = new BzOrderDO();
        order.setOrderType(0);
        order.setOrderFrom(1);
        order.setCreateTime(LocalDateTime.of(2026, 12, 3, 10, 0));
        order.setPayAmount(new BigDecimal("44.10"));
        order.setGoodsAmount(new BigDecimal("81.90"));
        order.setActivityDiscountAmount(new BigDecimal("1.00"));
        order.setOrderSn("TEST-COLUMNS");

        var smallItem = new BzOrderProductVO();
        smallItem.setGoodsName("鸡肉卷");
        smallItem.setGoodsNum(1);
        smallItem.setGoodsShowPrice(new BigDecimal("5"));
        var longItem = new BzOrderProductVO();
        longItem.setGoodsName("A款超长名称套餐拼盘附加配菜");
        longItem.setGoodsNum(12);
        longItem.setGoodsShowPrice(new BigDecimal("76.90"));
        var activity = new BzOrderProductVO();
        activity.setGoodsName("第二件半价（A款超长名称套餐拼盘附加配菜）");
        activity.setGoodsShowPrice(new BigDecimal("36.8"));
        activity.setActivityType(1);

        for (boolean large : List.of(false, true)) {
            var config = new PrintConfigVO();
            config.getStore().getProductInformation().setTextSize(large ? 0 : 1);
            config.getStore().getOtherInformation().setTextSize(large ? 1 : 0);
            config.getStore().getTotalInformation().setTextSize(large ? 1 : 0);
            String receipt = MultiReceiptTemplate.getTemplateYu(1, 1, config, order, List.of(smallItem, longItem),
                    "A01", List.of(), new StoreDTO(), List.of(activity), 0);
            int productScale = large ? 2 : 1;
            int otherScale = large ? 1 : 2;
            assertReceiptColumn(receipt, "5.00", 30, productScale);
            assertReceiptColumn(receipt, "76.90", 30, productScale);
            assertReceiptColumn(receipt, "81.90", 30, otherScale);
            assertReceiptColumn(receipt, "-36.80", 30, otherScale);
            assertReceiptColumn(receipt, "-1.00", 30, otherScale);
            assertReceiptColumn(receipt, "1份", 18, productScale);
            assertReceiptColumn(receipt, "12份", 18, productScale);
            assertReceiptColumn(receipt, "13份", 18, otherScale);
        }
    }

    private void assertReceiptColumn(String receipt, String value, int column, int scale) {
        var matcher = java.util.regex.Pattern.compile("(?m)^[^\r\n]*?" + java.util.regex.Pattern.quote(value))
                .matcher(receipt.replaceAll("<BR>", "\n").replaceAll("<[^>]+>", ""));
        assertTrue(matcher.find(), receipt);
        assertEquals(column, matcher.group().getBytes(java.nio.charset.Charset.forName("GBK")).length * scale, receipt);
    }

    private void assertActivityBlock(String receipt) {
        assertTrue(receipt.matches("(?s).*优惠信息\n\n(?:<[^>]+>)*  买一送一.*-19\\.00.*<BR>--------------------------------\n.*"),
                receipt);
    }

    private String receipt(BzOrderDO order, int printerType,
                           List<BzOrderProductVO> activities) {
        return MultiReceiptTemplate.getTemplateYu(1, printerType, new PrintConfigVO(), order,
                List.of(), "A01", List.of(), new StoreDTO(), activities, 0);
    }
}
