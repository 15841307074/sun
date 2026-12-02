package com.htyoudao.youdao.module.order.dal.mysql;

import com.baomidou.dynamic.datasource.annotation.DS;
import com.htyoudao.youdao.framework.mybatis.core.mapper.BaseMapperX;
import com.htyoudao.youdao.framework.mybatis.core.query.LambdaQueryWrapperX;
import com.htyoudao.youdao.framework.sharding.core.enums.DsNameConstants;
import com.htyoudao.youdao.module.order.controller.admin.order.vo.BzOrderProductVO;
import com.htyoudao.youdao.module.order.dal.dataobject.order.BzOrderCondimentsDO;
import com.htyoudao.youdao.module.order.dal.dataobject.order.BzOrderProductDO;
import org.apache.ibatis.annotations.Mapper;
import org.apache.ibatis.annotations.Param;

import com.htyoudao.youdao.module.order.dal.dataobject.order.ReceiptOption;

import java.time.LocalDateTime;
import java.util.List;

@Mapper
public interface BzOrderCondimentsMapper extends BaseMapperX<BzOrderCondimentsDO> {

    /** 实际小票按订单号读取单品与套餐的属性和小料。 */
    List<ReceiptOption> selectReceiptOptions(@Param("orderSn") String orderSn);

    @DS(DsNameConstants.MASTER)
    List<ReceiptOption> selectSimulationList(@Param("tableFix") String tableFix,
                                                   @Param("orderSn") String orderSn);

    default List<BzOrderCondimentsDO> selectList(List<String> orderSns, LocalDateTime[] createTimes) {
        LambdaQueryWrapperX<BzOrderCondimentsDO> query = new LambdaQueryWrapperX<BzOrderCondimentsDO>()
                .inIfPresent(BzOrderCondimentsDO::getOrderSn, orderSns)
                .betweenIfPresent(BzOrderCondimentsDO::getCreateTime, createTimes);
        return selectList(query);
    }
}
