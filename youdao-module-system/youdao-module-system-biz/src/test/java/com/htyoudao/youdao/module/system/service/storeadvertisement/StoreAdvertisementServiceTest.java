package com.htyoudao.youdao.module.system.service.storeadvertisement;

import com.htyoudao.youdao.framework.common.exception.ServiceException;
import com.htyoudao.youdao.framework.context.BusinessContextHolder;
import com.htyoudao.youdao.module.system.controller.admin.store.vo.advertisement.StoreAdvertisementSaveReqVO;
import com.htyoudao.youdao.module.system.dal.dataobject.storeadvertisement.StoreAdvertisementDO;
import com.htyoudao.youdao.module.system.dal.dataobject.storeadvertisement.StoreAdvertisementStoreDO;
import com.htyoudao.youdao.module.system.service.org.OrgStoreSelectService;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementMapper;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementStoreMapper;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.mockito.InjectMocks;
import org.mockito.Mock;
import org.mockito.junit.jupiter.MockitoExtension;

import java.time.LocalDateTime;
import java.util.List;
import java.util.Set;

import static com.htyoudao.youdao.module.system.enums.ErrorCodeConstants.STORE_ADVERTISEMENT_DEFAULT_NOT_OPERABLE;
import static com.htyoudao.youdao.module.system.enums.ErrorCodeConstants.STORE_ADVERTISEMENT_NOT_ENABLED;
import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.*;

@ExtendWith(MockitoExtension.class)
class StoreAdvertisementServiceTest {
    @Mock
    private StoreAdvertisementMapper mapper;
    @Mock
    private StoreAdvertisementStoreMapper relations;
    @Mock
    private StoreAdvertisementCacheService cache;
    @Mock
    private OrgStoreSelectService storeSelectService;
    @InjectMocks
    private StoreAdvertisementServiceImpl service;

    /** 设置测试项目及广告开关。 */
    @BeforeEach
    void prepare() {
        BusinessContextHolder.setBusinessId(10L);
        when(cache.isEnabled()).thenReturn(true);
    }

    /** 清理测试项目上下文。 */
    @AfterEach
    void reset() {
        BusinessContextHolder.clear();
    }

    /** 开关关闭时返回广告业务错误码，并跳过数据库。 */
    @Test
    void disabledFeatureReturnsProjectErrorCode() {
        when(cache.isEnabled()).thenReturn(false);

        assertEquals(STORE_ADVERTISEMENT_NOT_ENABLED.getCode(),
                assertThrows(ServiceException.class, () -> service.page(1, 20)).getCode());
        verifyNoInteractions(mapper, relations);
    }

    /** 同一广告重复发布时不修改优先级。 */
    @Test
    void publishingAgainKeepsOriginalTimestamp() {
        var original = ad(123L, false);
        original.setScope("SELECTED");
        original.setPublishStatus("PUBLISHED");
        original.setLastPublishedAt(LocalDateTime.of(2026, 12, 7, 10, 0));
        when(mapper.selectOne(any())).thenReturn(ad(1L, true), original);
        when(relations.selectList(any())).thenReturn(List.of());

        var result = service.publish(123L);

        assertEquals(original.getLastPublishedAt(), result.lastPublishedAt());
        assertNull(result.refreshVersion());
        verify(mapper, never()).updateById(any(StoreAdvertisementDO.class));
        verify(cache, never()).enqueue(anyLong(), anyBoolean(), anyCollection());
    }

    /** 系统默认图不得删除。 */
    @Test
    void systemDefaultCannotBeDeleted() {
        var original = ad(1L, true);
        original.setScope("ALL");
        when(mapper.selectOne(any())).thenReturn(original);

        assertEquals(STORE_ADVERTISEMENT_DEFAULT_NOT_OPERABLE.getCode(),
                assertThrows(ServiceException.class, () -> service.delete(1L)).getCode());
        verify(mapper, never()).deleteById(anyLong());
    }

    /** 已删除广告仍需按原门店范围刷新缓存。 */
    @Test
    void deletionQueuesRefreshForOriginalScope() {
        var original = ad(123L, false);
        original.setScope("SELECTED");
        original.setPublishStatus("PUBLISHED");
        when(mapper.selectOne(any())).thenReturn(ad(1L, true), original);
        var relation = new StoreAdvertisementStoreDO();
        relation.setStoreId(42L);
        when(relations.selectList(any())).thenReturn(List.of(relation));
        when(storeSelectService.storeIds(any())).thenReturn(List.of(42L));
        when(cache.enqueue(10L, false, List.of(42L))).thenReturn(75L);

        var result = service.delete(123L);

        assertEquals("75", result.refreshVersion());
        verify(mapper).deleteById(123L);
    }

    /** 已发布广告换覆盖门店后，新旧范围都要刷新。 */
    @Test
    void savingPublishedAdRefreshesOriginalAndNewStores() {
        var original = ad(123L, false);
        original.setScope("SELECTED");
        original.setPublishStatus("PUBLISHED");
        original.setImageUrl("test.png");
        LocalDateTime oldPublishedAt = LocalDateTime.of(2026, 12, 1, 10, 0);
        original.setLastPublishedAt(oldPublishedAt);
        var relation = new StoreAdvertisementStoreDO();
        relation.setStoreId(42L);
        when(mapper.selectOne(any())).thenReturn(ad(1L, true), original);
        when(relations.selectList(any())).thenReturn(List.of(relation));
        when(storeSelectService.storeIds(any())).thenReturn(List.of(42L, 43L));
        when(cache.enqueue(10L, false, Set.of(42L, 43L))).thenReturn(76L);
        var request = new StoreAdvertisementSaveReqVO();
        request.setId(123L);
        request.setName("门店活动");
        request.setImageUrl("test.png");
        request.setType(StoreAdvertisementSaveReqVO.Type.IMAGE);
        request.setScope(StoreAdvertisementSaveReqVO.Scope.SELECTED);
        request.setStoreIds(Set.of(43L));

        var result = service.update(request);

        assertTrue(result.lastPublishedAt().isAfter(oldPublishedAt));
        assertEquals("76", result.refreshVersion());
        verify(relations).insertStores(10L, 123L, List.of(43L));
    }

    /** 复制广告最小数据，时间和范围由用例指定。 */
    private StoreAdvertisementDO ad(long id, boolean defaultFlag) {
        var ad = new StoreAdvertisementDO();
        ad.setId(id);
        ad.setDefaultFlag(defaultFlag);
        return ad;
    }
}
