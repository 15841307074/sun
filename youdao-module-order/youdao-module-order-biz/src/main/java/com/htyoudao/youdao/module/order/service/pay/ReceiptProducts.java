package com.htyoudao.youdao.module.order.service.pay;

import com.htyoudao.youdao.module.order.controller.admin.order.vo.BzOrderProductVO;
import com.htyoudao.youdao.module.order.dal.dataobject.order.ReceiptOption;
import com.htyoudao.youdao.module.order.dal.dataobject.order.BzOrderProductSonDO;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.stream.Collectors;

/** 只处理打印副本，优惠明细仍从各原始订单行读取。 */
final class ReceiptProducts {
    private ReceiptProducts() {}

    /** 保留首行的原始份数，子品总数只属于这行，不能用合并后的份数去除。 */
    record Line(BzOrderProductVO product, int originalCopies) {
        int perSet(BzOrderProductSonDO child) {
            int total = child.getGoodsNum();
            // 旧数据不能整除时保留原值，避免截断或打印成零。
            return originalCopies > 0 && total % originalCopies == 0 ? total / originalCopies : total;
        }

        /** 拆分行的小料总份数、行金额按合并份数展示，单份数量和属性不变。 */
        List<ReceiptOption> printOptions(List<ReceiptOption> rows) {
            if (originalCopies <= 0 || product.getGoodsNum() == originalCopies) return rows;
            return rows.stream().map(row -> {
                if (Objects.equals(row.getDetailType(), ReceiptOption.FLAVOR)) return row;
                ReceiptOption copy = new ReceiptOption();
                copy.setCommodityGoodsid(row.getCommodityGoodsid());
                copy.setOrderProductSonId(row.getOrderProductSonId());
                copy.setDetailType(row.getDetailType());
                copy.setCondimentName(row.getCondimentName());
                copy.setCondimentNumber(row.getCondimentNumber());
                if (row.getTotalNumber() != null) {
                    copy.setTotalNumber((int) ((long) row.getTotalNumber() * product.getGoodsNum() / originalCopies));
                }
                if (row.getCondimentPrice() != null) {
                    copy.setCondimentPrice(row.getCondimentPrice().multiply(BigDecimal.valueOf(product.getGoodsNum()))
                            .divide(BigDecimal.valueOf(originalCopies), 2, RoundingMode.HALF_UP));
                }
                return copy;
            }).toList();
        }

        private Map<Option, Long> choices(List<ReceiptOption> rows) {
            return rows.stream().collect(Collectors.groupingBy(row -> new Option(row.getDetailType(),
                    row.getCondimentName(), row.getCondimentNumber(), perCopy(row.getTotalNumber()),
                    perCopy(row.getCondimentPrice())), Collectors.counting()));
        }

        private BigDecimal perCopy(Number total) {
            return total == null ? null : new BigDecimal(total.toString())
                    .divide(BigDecimal.valueOf(originalCopies), 12, RoundingMode.HALF_UP);
        }
    }

    private record Option(Integer type, String name, Integer number, BigDecimal quantity, BigDecimal price) {}
    private record Child(Long goodsId, Long commodityId, Long skuId, String name, String spec,
                         Integer giftId, BigDecimal price, int number, Map<Option, Long> choices) {}
    private record Selection(Integer tag, Long goodsId, Long commodityId, String name, Integer single,
                             String spec, String flavorName, String flavorValue, BigDecimal unitPrice,
                             Map<Child, Long> children, Map<Option, Long> options) {}

    /** 同一购物车行的普通部分和优惠部分共用 sendIntegral，满赠商品独立打印。 */
    static List<Line> group(List<BzOrderProductVO> products, Map<Long, List<BzOrderProductSonDO>> children,
                            Map<String, List<ReceiptOption>> options) {
        List<Line> result = new ArrayList<>();
        Set<Integer> activityTags = products.stream()
                .filter(p -> p.getActivityId() != null && !Objects.equals(p.getActivityType(), 11))
                .map(BzOrderProductVO::getSendIntegral).collect(Collectors.toSet());
        Map<Selection, Line> groups = new HashMap<>();
        for (BzOrderProductVO product : products) {
            Line line = new Line(product, Objects.requireNonNullElse(product.getGoodsNum(), 0));
            if (!activityTags.contains(product.getSendIntegral()) || line.originalCopies() <= 0
                    || Objects.equals(product.getActivityType(), 11)
                    || product.getGoodsId() == null || product.getGoodsShowPrice() == null) {
                result.add(line);
                continue;
            }
            Long id = product.getOrderProductId();
            List<BzOrderProductSonDO> childRows = children.getOrDefault(id, List.of());
            // 历史子品总数无法均分时，保留原行，避免与正常套餐误合并。
            if (childRows.stream().anyMatch(c -> c.getGoodsNum() % line.originalCopies() != 0)) {
                result.add(line);
                continue;
            }
            List<ReceiptOption> rows = options.getOrDefault(String.valueOf(id), List.of());
            Map<Long, List<ReceiptOption>> byChild = rows.stream().filter(r -> r.getOrderProductSonId() != null)
                    .collect(Collectors.groupingBy(ReceiptOption::getOrderProductSonId));
            // 不依赖子表返回顺序，并保留同款子品重复出现的次数。
            Map<Child, Long> items = childRows.stream()
                    .collect(Collectors.groupingBy(c -> new Child(c.getGoodsId(), c.getCommodityId(),
                            c.getOriginalSkuId(), c.getGoodsName(), c.getSpecValues(), c.getGiftId(),
                            c.getGoodsShowPrice(), line.perSet(c),
                            line.choices(byChild.getOrDefault(c.getOrderProductId(), List.of()))), Collectors.counting()));
            Map<Option, Long> extras = line.choices(rows.stream().filter(r -> r.getOrderProductSonId() == null).toList());
            Selection key = new Selection(product.getSendIntegral(), product.getGoodsId(), product.getCommodityId(),
                    product.getGoodsName(), product.getIsSingle(), product.getSpecValues(), product.getFlavorName(),
                    product.getFlavorValue(), product.getMoneyAmount(), items, extras);
            Line first = groups.putIfAbsent(key, line);
            if (first == null) {
                result.add(line);
            } else {
                BzOrderProductVO merged = first.product();
                merged.setGoodsNum(merged.getGoodsNum() + product.getGoodsNum());
                // goodsShowPrice 已是该行优惠前小计，优惠仍在下方单独展示。
                merged.setGoodsShowPrice(merged.getGoodsShowPrice().add(product.getGoodsShowPrice()));
            }
        }
        return result;
    }
}
