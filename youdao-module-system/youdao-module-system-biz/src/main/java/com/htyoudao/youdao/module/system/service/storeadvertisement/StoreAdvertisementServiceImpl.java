package com.htyoudao.youdao.module.system.service.storeadvertisement;

import com.baomidou.mybatisplus.core.toolkit.Wrappers;
import com.baomidou.mybatisplus.extension.plugins.pagination.Page;
import com.htyoudao.youdao.framework.common.exception.ServiceException;
import com.htyoudao.youdao.framework.common.pojo.PageResult;
import com.htyoudao.youdao.framework.context.BusinessContextHolder;
import com.htyoudao.youdao.framework.datapermission.core.util.DataPermissionUtils;
import com.htyoudao.youdao.framework.security.core.util.SecurityFrameworkUtils;
import com.htyoudao.youdao.module.infra.api.file.FileApi;
import com.htyoudao.youdao.module.system.controller.admin.orgstore.vo.OrgStoreSelectReqVO;
import com.htyoudao.youdao.module.system.controller.admin.store.vo.advertisement.StoreAdvertisementRespVO;
import com.htyoudao.youdao.module.system.controller.admin.store.vo.advertisement.StoreAdvertisementSaveReqVO;
import com.htyoudao.youdao.module.system.dal.dataobject.store.SystemStoreInfoDO;
import com.htyoudao.youdao.module.system.dal.dataobject.storeadvertisement.StoreAdvertisementDO;
import com.htyoudao.youdao.module.system.dal.dataobject.storeadvertisement.StoreAdvertisementStoreDO;
import com.htyoudao.youdao.module.system.dal.mysql.store.SystemStoreInfoMapper;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementMapper;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementRefreshMapper;
import com.htyoudao.youdao.module.system.dal.mysql.storeadvertisement.StoreAdvertisementStoreMapper;
import com.htyoudao.youdao.module.system.service.org.OrgStoreSelectService;
import com.htyoudao.youdao.module.system.service.permission.PermissionService;
import lombok.RequiredArgsConstructor;
import org.apache.dubbo.config.annotation.DubboReference;
import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.util.DigestUtils;
import org.springframework.util.StringUtils;
import org.springframework.web.multipart.MultipartFile;

import javax.imageio.ImageIO;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.time.LocalDateTime;
import java.util.*;
import java.util.stream.Collectors;

@Service
@RequiredArgsConstructor
public class StoreAdvertisementServiceImpl implements StoreAdvertisementService {
    private static final String ALL = "ALL";
    private static final String DRAFT = "DRAFT";
    private static final String PUBLISHED = "PUBLISHED";
    private static final int MAX_UPLOAD_BYTES = 5 * 1024 * 1024;

    private final StoreAdvertisementMapper mapper;
    private final StoreAdvertisementStoreMapper relations;
    private final StoreAdvertisementRefreshMapper jobs;
    private final SystemStoreInfoMapper stores;
    private final StoreAdvertisementCacheService cache;
    private final PermissionService permissions;
    private final OrgStoreSelectService selectService;
    private final StringRedisTemplate redis;

    @DubboReference(check = false)
    private FileApi files;

    /** 分页读取广告并按门店权限标识可操作项。 */
    @Override
    public PageResult<StoreAdvertisementRespVO> page(int pageNo, int pageSize) {
        long businessId = business();
        var page = mapper.selectPage(new Page<>(pageNo, pageSize), Wrappers.<StoreAdvertisementDO>lambdaQuery()
                .eq(StoreAdvertisementDO::getBusinessId, businessId)
                .orderByDesc(StoreAdvertisementDO::getDefaultFlag, StoreAdvertisementDO::getLastPublishedAt,
                        StoreAdvertisementDO::getId));
        if (page.getRecords().isEmpty()) {
            return new PageResult<>(List.of(), page.getTotal());
        }
        List<Long> listedIds = page.getRecords().stream().map(StoreAdvertisementDO::getId).toList();
        Map<Long, List<Long>> selectedIds = relations.selectList(Wrappers.<StoreAdvertisementStoreDO>lambdaQuery()
                .eq(StoreAdvertisementStoreDO::getBusinessId, businessId)
                .in(StoreAdvertisementStoreDO::getAdId, listedIds)).stream()
                .collect(Collectors.groupingBy(StoreAdvertisementStoreDO::getAdId,
                        Collectors.mapping(StoreAdvertisementStoreDO::getStoreId, Collectors.toList())));
        boolean allPermission = hasProjectPermission(businessId);
        Set<Long> visible = allPermission ? Set.of() : visibleStores(selectedIds.values().stream()
                .flatMap(Collection::stream).collect(Collectors.toSet()));
        long storeCount = projectStoreCount(businessId);
        return new PageResult<>(page.getRecords().stream().map(ad -> {
            List<Long> ids = selectedIds.getOrDefault(ad.getId(), List.of());
            boolean canOperate = allPermission || !ALL.equals(ad.getScope()) && visible.containsAll(ids);
            return response(ad, List.of(), ALL.equals(ad.getScope()) ? storeCount : ids.size(), canOperate);
        }).toList(), page.getTotal());
    }

    /** 读取广告详情和已选门店。 */
    @Override
    public StoreAdvertisementRespVO get(long id) {
        long businessId = business();
        StoreAdvertisementDO ad = getAd(businessId, id);
        List<Long> ids = selectedIds(businessId, id);
        boolean canOperate = hasProjectPermission(businessId)
                || !ALL.equals(ad.getScope()) && visibleStores(new HashSet<>(ids)).containsAll(ids);
        return response(ad, canOperate ? ids : List.of(), ALL.equals(ad.getScope()) ? projectStoreCount(businessId) : ids.size(),
                canOperate);
    }

    /** 校验图片内容并存入项目的广告素材目录。 */
    @Override
    public String upload(MultipartFile file) {
        long businessId = business();
        if (file.isEmpty() || file.getSize() > MAX_UPLOAD_BYTES) {
            throw bad("请选择不超过 5 MB 的 JPG 或 PNG 图片");
        }
        try {
            byte[] content = file.getBytes();
            if (content.length > MAX_UPLOAD_BYTES) {
                throw bad("广告图片不能超过 5 MB");
            }
            String suffix = imageSuffix(content);
            String url = files.createFile("store-advertisement/" + businessId + "/" + UUID.randomUUID() + suffix, content);
            if (!StringUtils.hasText(url)) {
                throw bad("广告图片上传失败");
            }
            redis.opsForValue().set(uploadKey(businessId, url), "1", Duration.ofDays(1));
            return url;
        } catch (IOException ex) {
            throw bad("广告图片读取失败");
        }
    }

    /** 仅接受可读取图片头的 JPEG 或 PNG。 */
    private String imageSuffix(byte[] content) throws IOException {
        try (var stream = ImageIO.createImageInputStream(new ByteArrayInputStream(content))) {
            var readers = ImageIO.getImageReaders(stream);
            if (readers.hasNext()) {
                var reader = readers.next();
                try {
                    reader.setInput(stream);
                    String format = reader.getFormatName().toLowerCase(Locale.ROOT);
                    if (reader.getWidth(0) > 0 && reader.getHeight(0) > 0) {
                        if ("jpeg".equals(format)) {
                            return ".jpg";
                        }
                        if ("png".equals(format)) {
                            return ".png";
                        }
                    }
                } finally {
                    reader.dispose();
                }
            }
        }
        throw bad("广告图片仅支持 JPG 和 PNG");
    }

    /** 新建广告草稿，等待手动发布。 */
    @Override
    @Transactional(rollbackFor = Exception.class)
    public String create(StoreAdvertisementSaveReqVO req) {
        long businessId = business();
        validateUpload(businessId, req.getImageUrl(), null);
        Set<Long> ids = validateSave(businessId, req);
        lockProject(businessId);
        StoreAdvertisementDO ad = new StoreAdvertisementDO();
        ad.setBusinessId(businessId);
        ad.setDefaultFlag(false);
        ad.setPublishStatus(DRAFT);
        apply(ad, req);
        mapper.insert(ad);
        saveRelations(businessId, ad.getId(), ids);
        return ad.getId().toString();
    }

    /** 保存广告，已发布时刷新新旧范围。 */
    @Override
    @Transactional(rollbackFor = Exception.class)
    public StoreAdvertisementRespVO.Change update(StoreAdvertisementSaveReqVO req) {
        long businessId = business();
        if (req.getId() == null) {
            throw bad("请选择广告图");
        }
        lockProject(businessId);
        StoreAdvertisementDO ad = getAd(businessId, req.getId());
        List<Long> oldIds = existingScope(businessId, ad);
        validateUpload(businessId, req.getImageUrl(), ad.getImageUrl());
        boolean all = ALL.equals(ad.getScope());
        Set<Long> affected = new HashSet<>(oldIds);
        if (Boolean.TRUE.equals(ad.getDefaultFlag())) {
            ad.setImageUrl(req.getImageUrl());
        } else {
            Set<Long> newIds = validateSave(businessId, req);
            apply(ad, req);
            all |= ALL.equals(ad.getScope());
            affected.addAll(newIds);
            saveRelations(businessId, ad.getId(), newIds);
        }
        boolean published = PUBLISHED.equals(ad.getPublishStatus());
        if (published) {
            ad.setLastPublishedAt(LocalDateTime.now());
        }
        mapper.updateById(ad);
        Long version = published ? cache.enqueue(businessId, all, affected) : null;
        return change(ad, version);
    }

    /** 发布草稿，重复调用保留首次发布时间。 */
    @Override
    @Transactional(rollbackFor = Exception.class)
    public StoreAdvertisementRespVO.Change publish(long id) {
        long businessId = business();
        lockProject(businessId);
        StoreAdvertisementDO ad = getAd(businessId, id);
        requireCustom(ad);
        List<Long> ids = existingScope(businessId, ad);
        if (PUBLISHED.equals(ad.getPublishStatus())) {
            return change(ad, null);
        }
        ad.setPublishStatus(PUBLISHED);
        ad.setLastPublishedAt(LocalDateTime.now());
        mapper.updateById(ad);
        return change(ad, cache.enqueue(businessId, ALL.equals(ad.getScope()), ids));
    }

    /** 删除自定义广告，发布过的广告需要重算原范围。 */
    @Override
    @Transactional(rollbackFor = Exception.class)
    public StoreAdvertisementRespVO.Change delete(long id) {
        long businessId = business();
        lockProject(businessId);
        StoreAdvertisementDO ad = getAd(businessId, id);
        requireCustom(ad);
        List<Long> ids = existingScope(businessId, ad);
        relations.deleteForAd(businessId, id);
        mapper.deleteById(id);
        Long version = PUBLISHED.equals(ad.getPublishStatus())
                ? cache.enqueue(businessId, ALL.equals(ad.getScope()), ids) : null;
        return new StoreAdvertisementRespVO.Change("DELETED", ad.getLastPublishedAt(), versionString(version));
    }

    /** 查询当前项目的缓存任务进度。 */
    @Override
    public String refreshStatus(long version) {
        long businessId = business();
        var job = jobs.selectById(version);
        if (job == null || !Objects.equals(businessId, job.getBusinessId())) {
            throw bad("广告刷新任务不存在");
        }
        return job.getStatus();
    }

    /** 预览指定门店的广告组合，缺码时使用默认图片。 */
    @Override
    public Preview preview(String imageUrl, StoreAdvertisementSaveReqVO.Type type, long storeId) {
        long businessId = business();
        requireScope(businessId, false, Set.of(storeId));
        StoreAdvertisementDO stored = mapper.selectOne(Wrappers.<StoreAdvertisementDO>lambdaQuery()
                .eq(StoreAdvertisementDO::getBusinessId, businessId).eq(StoreAdvertisementDO::getImageUrl, imageUrl)
                .last("LIMIT 1"));
        validateUpload(businessId, imageUrl, stored == null ? null : stored.getImageUrl());
        if (type == StoreAdvertisementSaveReqVO.Type.IMAGE) {
            return new Preview(imageUrl, null, "IMAGE", false);
        }
        SystemStoreInfoDO store = DataPermissionUtils.executeIgnore(() -> stores.selectById(storeId));
        if (store == null || !Objects.equals(store.getBusinessId(), businessId)) {
            throw bad("门店不存在");
        }
        if (!StringUtils.hasText(store.getStoreQrcodeImage())) {
            return new Preview(getDefault(businessId, false).getImageUrl(), null, "IMAGE", true);
        }
        return new Preview(imageUrl, store.getStoreQrcodeImage(), "QR_OVERLAY_CENTER", false);
    }

    /** 校验自定义广告字段和选店权限。 */
    private Set<Long> validateSave(long businessId, StoreAdvertisementSaveReqVO req) {
        if (!StringUtils.hasText(req.getName()) || req.getType() == null || req.getScope() == null) {
            throw bad("请填写广告名称、广告类型和适用门店");
        }
        boolean all = req.getScope() == StoreAdvertisementSaveReqVO.Scope.ALL;
        Set<Long> ids = all || req.getStoreIds() == null ? Set.of() : req.getStoreIds();
        if (!all && ids.isEmpty()) {
            throw bad("请至少选择一家门店");
        }
        requireScope(businessId, all, ids);
        return ids;
    }

    /** 更新自定义广告内容。 */
    private void apply(StoreAdvertisementDO ad, StoreAdvertisementSaveReqVO req) {
        ad.setName(req.getName().trim());
        ad.setImageUrl(req.getImageUrl());
        ad.setType(req.getType().name());
        ad.setScope(req.getScope().name());
    }

    /** 更新广告和指定门店的关联。 */
    private void saveRelations(long businessId, long adId, Set<Long> ids) {
        relations.deleteForAd(businessId, adId);
        List<Long> sorted = ids.stream().sorted().toList();
        for (int from = 0; from < sorted.size(); from += 500) {
            relations.insertStores(businessId, adId, sorted.subList(from, Math.min(from + 500, sorted.size())));
        }
    }

    /** 先核对原覆盖范围，避免缩范围时越权。 */
    private List<Long> existingScope(long businessId, StoreAdvertisementDO ad) {
        List<Long> ids = selectedIds(businessId, ad.getId());
        if (!hasProjectPermission(businessId)) {
            requireScope(businessId, ALL.equals(ad.getScope()), new HashSet<>(ids));
        }
        return ids;
    }

    /** 查询广告关联的门店编号。 */
    private List<Long> selectedIds(long businessId, long adId) {
        return relations.selectList(Wrappers.<StoreAdvertisementStoreDO>lambdaQuery()
                .eq(StoreAdvertisementStoreDO::getBusinessId, businessId)
                .eq(StoreAdvertisementStoreDO::getAdId, adId)).stream()
                .map(StoreAdvertisementStoreDO::getStoreId).sorted().toList();
    }

    /** 校验全项目权限或所选门店权限。 */
    private void requireScope(long businessId, boolean all, Set<Long> ids) {
        if (all ? !hasProjectPermission(businessId) : !visibleStores(ids).containsAll(ids)) {
            throw new ServiceException(403, "没有相应门店的广告图操作权限");
        }
    }

    /** 复用门店选择器的数据权限规则。 */
    private Set<Long> visibleStores(Set<Long> ids) {
        if (ids.isEmpty()) {
            return Set.of();
        }
        OrgStoreSelectReqVO req = new OrgStoreSelectReqVO();
        req.setFilterClosedStore(false);
        req.setIncludeStoreIds(ids);
        return new HashSet<>(selectService.storeIds(req));
    }

    /** 检查当前账号的项目级数据权限。 */
    private boolean hasProjectPermission(long businessId) {
        Long userId = SecurityFrameworkUtils.getLoginUserId();
        return userId != null && Boolean.TRUE.equals(permissions.getDeptDataPermission(userId, businessId).getAll());
    }

    /** 获取项目锁，按提交顺序登记缓存版本。 */
    private void lockProject(long businessId) {
        getDefault(businessId, true);
    }

    /** 读取系统默认图，写入时锁住项目默认行。 */
    private StoreAdvertisementDO getDefault(long businessId, boolean lock) {
        var query = Wrappers.<StoreAdvertisementDO>lambdaQuery().eq(StoreAdvertisementDO::getBusinessId, businessId)
                .eq(StoreAdvertisementDO::getDefaultFlag, true);
        if (lock) {
            query.last("FOR UPDATE");
        }
        StoreAdvertisementDO ad = mapper.selectOne(query);
        if (ad == null) {
            throw bad("请先初始化当前项目的系统默认广告图");
        }
        return ad;
    }

    /** 查询当前项目的单条广告。 */
    private StoreAdvertisementDO getAd(long businessId, long id) {
        StoreAdvertisementDO ad = mapper.selectOne(Wrappers.<StoreAdvertisementDO>lambdaQuery()
                .eq(StoreAdvertisementDO::getBusinessId, businessId).eq(StoreAdvertisementDO::getId, id));
        if (ad == null) {
            throw bad("门店广告图不存在");
        }
        return ad;
    }

    /** 拒绝对系统默认图执行发布和删除。 */
    private void requireCustom(StoreAdvertisementDO ad) {
        if (Boolean.TRUE.equals(ad.getDefaultFlag())) {
            throw bad("系统默认广告图仅支持修改图片");
        }
    }

    /** 校验图片来自当前项目的广告上传接口。 */
    private void validateUpload(long businessId, String url, String savedUrl) {
        if (!Objects.equals(url, savedUrl) && !Boolean.TRUE.equals(redis.hasKey(uploadKey(businessId, url)))) {
            throw bad("请通过门店广告图上传接口上传图片");
        }
    }

    /** 构造临时素材凭证键。 */
    private String uploadKey(long businessId, String url) {
        return "store:advertisement:upload:" + businessId + ":"
                + DigestUtils.md5DigestAsHex(url.getBytes(StandardCharsets.UTF_8));
    }

    /** 计算全部门店规则覆盖的门店数。 */
    private long projectStoreCount(long businessId) {
        return DataPermissionUtils.executeIgnore(() -> stores.selectCount(Wrappers.<SystemStoreInfoDO>lambdaQuery()
                .eq(SystemStoreInfoDO::getBusinessId, businessId)));
    }

    /** 组装广告管理列表和详情字段。 */
    private StoreAdvertisementRespVO response(StoreAdvertisementDO ad, List<Long> ids, long count, boolean canOperate) {
        boolean custom = !Boolean.TRUE.equals(ad.getDefaultFlag());
        return new StoreAdvertisementRespVO(ad.getId(), ad.getName(), ad.getImageUrl(), ad.getScope(), ad.getType(),
                ad.getDefaultFlag(), ad.getPublishStatus(), ad.getLastPublishedAt(), count,
                ids.stream().map(String::valueOf).toList(), canOperate, canOperate && custom,
                canOperate && custom && DRAFT.equals(ad.getPublishStatus()));
    }

    /** 组装保存和发布结果。 */
    private StoreAdvertisementRespVO.Change change(StoreAdvertisementDO ad, Long version) {
        return new StoreAdvertisementRespVO.Change(ad.getPublishStatus(), ad.getLastPublishedAt(), versionString(version));
    }

    /** 按字符串返回缓存版本。 */
    private String versionString(Long version) {
        return version == null ? null : version.toString();
    }

    /** 获取广告模块当前项目。 */
    private long business() {
        if (!cache.isEnabled()) {
            throw bad("门店广告图功能尚未启用");
        }
        return BusinessContextHolder.getRequiredBusinessId();
    }

    /** 构造广告业务错误。 */
    private ServiceException bad(String message) {
        return new ServiceException(400, message);
    }
}
