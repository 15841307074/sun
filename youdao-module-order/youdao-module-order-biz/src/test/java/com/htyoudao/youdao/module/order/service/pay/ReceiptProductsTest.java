package com.htyoudao.youdao.module.order.service.pay;

import com.htyoudao.youdao.module.order.controller.admin.order.vo.BzOrderProductVO;
import com.htyoudao.youdao.module.order.dal.dataobject.order.BzOrderProductSonDO;
import com.htyoudao.youdao.module.order.controller.print.VO.PrintConfigVO;
import com.htyoudao.youdao.module.order.util.MultiReceiptTemplate;
import com.htyoudao.youdao.module.order.dal.dataobject.order.ReceiptOption;
import org.junit.jupiter.api.Test;

import java.math.BigDecimal;
import java.util.List;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

class ReceiptProductsTest {
    @Test
    void printsPerSetQuantitiesWithoutChangingTheStoredTotals() {
        var meal = meal(1, 6, false);
        var burger = child("香辣鸡腿堡", 6);
        var addon = child("加价购", 12);
        addon.setGiftId(1);
        var lines = ReceiptProducts.group(List.of(meal), Map.of(1L, List.of(burger, addon)), Map.of());
        assertEquals(6, lines.get(0).product().getGoodsNum());
        assertEquals(1, lines.get(0).perSet(burger));
        assertEquals(2, lines.get(0).perSet(addon));
        assertEquals(12, addon.getGoodsNum());
    }

    @Test
    void mergesThreePlusThreeEvenWhenChildrenAreReadInDifferentOrder() {
        var products = List.of(meal(1, 3, false), meal(2, 3, true));
        var children = Map.of(1L, List.of(child("香辣鸡腿堡", 3), child("薯饼", 3)),
                2L, List.of(child("薯饼", 3), child("香辣鸡腿堡", 3)));
        var lines = ReceiptProducts.group(products, children, Map.of());
        assertEquals(1, lines.size());
        assertEquals(6, lines.get(0).product().getGoodsNum());
        assertEquals(new BigDecimal("89.94"), lines.get(0).product().getGoodsShowPrice());
        assertEquals(1, lines.get(0).perSet(children.get(1L).get(0)));
    }

    @Test
    void printsTwoPlusTwoWithOneSetOfDetails() {
        var products = List.of(meal(1, 2, false), meal(2, 2, true));
        var burger = child("香辣鸡腿堡", 2);
        var children = Map.of(1L, List.of(burger), 2L, List.of(child("香辣鸡腿堡", 2)));
        var lines = ReceiptProducts.group(products, children, Map.of());
        assertEquals(1, lines.size());
        var line = lines.get(0);
        line.product().setDescribeList(List.of("-" + burger.getGoodsName() + "*" + line.perSet(burger)));
        var receipt = MultiReceiptTemplate.buildProductListFe(1, List.of(line.product()), 1, new PrintConfigVO());
        assertTrue(receipt.contains("4份"), receipt);
        assertTrue(receipt.contains("59.96"), receipt);
        assertTrue(receipt.contains("香辣鸡腿堡*1"), receipt);
    }

    @Test
    void combinesOnlyMatchingOptionsAndPreservesTheOrderSnapshot() {
        ReceiptOption left = topping("芝士", 2);
        ReceiptOption right = topping("菠萝", 1);
        var rows = Map.of("1", List.of(left), "2", List.of(right));
        var products = List.of(meal(1, 2, false), meal(2, 1, true));
        products.forEach(p -> p.setIsSingle(1));
        assertEquals(2, ReceiptProducts.group(products, Map.of(), rows).size());
        right.setCondimentName("芝士");
        var lines = ReceiptProducts.group(products, Map.of(), rows);
        assertEquals(1, lines.size());
        var merged = lines.get(0).printOptions(rows.get("1")).get(0);
        assertEquals(3, merged.getTotalNumber());
        assertEquals(new BigDecimal("6.00"), merged.getCondimentPrice());
        assertEquals(2, left.getTotalNumber());
    }

    private ReceiptOption topping(String name, int total) {
        var row = new ReceiptOption();
        row.setCondimentName(name);
        row.setCondimentNumber(1);
        row.setTotalNumber(total);
        row.setCondimentPrice(BigDecimal.valueOf(total * 2L));
        return row;
    }

    @Test
    void onlyMergesMatchingActivityRows() {
        var first = meal(1, 1, false);
        var second = meal(2, 1, false);
        assertEquals(2, ReceiptProducts.group(List.of(first, second), Map.of(), Map.of()).size());
        second.setActivityId(100L);
        second.setFlavorValue("辣");
        assertEquals(2, ReceiptProducts.group(List.of(first, second), Map.of(), Map.of()).size());
        second.setFlavorValue(null);
        second.setSendIntegral(2);
        assertEquals(2, ReceiptProducts.group(List.of(first, second), Map.of(), Map.of()).size());
    }

    @Test
    void normalizesUnequalSplitsBeforeComparingSelections() {
        var products = List.of(meal(1, 1, true), meal(2, 2, false));
        var children = Map.of(1L, List.of(child("薯饼", 2)), 2L, List.of(child("薯饼", 4)));
        var lines = ReceiptProducts.group(products, children, Map.of());
        assertEquals(1, lines.size());
        assertEquals(3, lines.get(0).product().getGoodsNum());
        assertEquals(2, lines.get(0).perSet(children.get(1L).get(0)));
    }

    @Test
    void keepsDifferentCombinationsAndUnrelatedProductsSeparate() {
        var products = List.of(meal(1, 2, false), meal(2, 2, true), meal(3, 2, false), meal(4, 2, false));
        products.get(2).setGoodsId(99L);
        products.get(3).setActivityType(11);
        var children = Map.of(1L, List.of(child("薯饼", 2)), 2L, List.of(child("薯饼", 4)),
                3L, List.of(child("薯饼", 2)), 4L, List.of(child("薯饼", 2)));
        assertEquals(4, ReceiptProducts.group(products, children, Map.of()).size());
    }

    @Test
    void keepsOriginalQuantityForInvalidOldData() {
        assertEquals(3, new ReceiptProducts.Line(meal(1, 0, false), 0).perSet(child("薯饼", 3)));
        assertEquals(3, new ReceiptProducts.Line(meal(2, 2, false), 2).perSet(child("薯饼", 3)));
    }

    @Test
    void doesNotMergeAnIndivisibleLegacyChildWithARegularMeal() {
        var products = List.of(meal(1, 2, false), meal(2, 1, true));
        var children = Map.of(1L, List.of(child("薯饼", 3)), 2L, List.of(child("薯饼", 3)));
        var lines = ReceiptProducts.group(products, children, Map.of());
        assertEquals(2, lines.size());
        assertEquals(2, lines.get(0).product().getGoodsNum());
        assertEquals(3, lines.get(0).perSet(children.get(1L).get(0)));
    }

    @Test
    void matchesOptionsByChildAndKeepsTheOriginalAddonQuantity() {
        var first = child("炸鸡", 2);
        var second = child("炸鸡", 4);
        first.setGiftId(1);
        second.setGiftId(1);
        first.setOrderProductId(101L);
        second.setOrderProductId(201L);
        var children = Map.of(1L, List.of(first), 2L, List.of(second));
        var left = topping("芝士", 2);
        var right = topping("菠萝", 4);
        left.setOrderProductSonId(101L);
        right.setOrderProductSonId(201L);
        var rows = Map.of("1", List.of(left), "2", List.of(right));
        var products = List.of(meal(1, 1, false), meal(2, 2, true));
        assertEquals(2, ReceiptProducts.group(products, children, rows).size());
        right.setCondimentName("芝士");
        var lines = ReceiptProducts.group(products, children, rows);
        assertEquals(1, lines.size());
        assertEquals(3, lines.get(0).product().getGoodsNum());
        assertEquals(2, lines.get(0).perSet(first));
        assertEquals(6, lines.get(0).printOptions(rows.get("1")).get(0).getTotalNumber());
        assertEquals(2, left.getTotalNumber());
    }

    private BzOrderProductVO meal(long id, int copies, boolean discounted) {
        var product = new BzOrderProductVO();
        product.setOrderProductId(id);
        product.setSendIntegral(1);
        product.setGoodsId(10L);
        product.setGoodsName("双堡自选餐");
        product.setIsSingle(2);
        product.setGoodsNum(copies);
        product.setMoneyAmount(new BigDecimal("14.99"));
        product.setGoodsShowPrice(product.getMoneyAmount().multiply(BigDecimal.valueOf(copies)));
        if (discounted) {
            product.setActivityId(100L);
            product.setActivityType(1);
        }
        return product;
    }

    private BzOrderProductSonDO child(String name, int quantity) {
        var child = new BzOrderProductSonDO();
        child.setGoodsName(name);
        child.setGoodsNum(quantity);
        return child;
    }
}
