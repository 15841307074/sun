# 门店广告图接口

新环境执行 [建表和初始化 SQL](../sql/store_advertisement.sql)，为使用门店广告的项目初始化系统默认图。已建旧版表的环境在停止旧版 System 实例后执行 [数字字段迁移 SQL](../sql/store_advertisement_numeric_migration.sql)，再启动新版。

## 后台

前缀为 /admin-api/system/store/advertisement。沿用登录凭证和 business-id 请求头。

| 方法 | 路径 | 入参和返回 |
| --- | --- | --- |
| GET | /page | pageNo、pageSize，返回分页列表和操作权限 |
| GET | /get | id，返回详情和指定门店 ID |
| POST | /upload | Multipart file，返回图片 URL 字符串。仅支持 JPG、PNG，最大 5 MB |
| POST | /create | 保存参数，返回草稿 ID 字符串 |
| PUT | /update | id 和保存参数，返回发布状态和缓存版本。默认图只传 id 与 imageUrl |
| PUT | /publish | JSON 请求体 id，返回发布状态、发布时间和缓存版本 |
| DELETE | /delete | 查询参数 id，返回删除结果及缓存版本 |
| POST | /preview | imageUrl、type、storeId，返回合成参数和缺码提示 |
| GET | /refresh-status | refreshVersion，返回数字 0 待刷新、1 重试中、2 已完成 |

保存参数为 name、imageUrl、type、scope 和 storeIds。名称必填，最多 20 字。scope 为 1 时至少选择一家门店，为 0 时要求全项目数据权限。新素材先走上传接口，雪花 ID 和刷新版本按字符串处理。

| 字段 | 数字含义 |
| --- | --- |
| type | 0 普通广告图，1 扫码点餐 |
| scope | 0 全部门店，1 指定门店 |
| defaultFlag | 0 自定义图，1 系统默认图 |
| publishStatus | 0 待发布，1 已发布，2 已删除（删除接口返回） |

草稿不会进入设备展示。已发布广告可编辑和删除，编辑时重新记录最后发布时间。默认图只能换图。保存已发布广告、发布或删除后，系统在事务提交后直接失效缓存。单店及不超过 200 家的指定门店只失效对应缓存，全项目或超过 200 家时只更新项目缓存版本。设备下次取图时按需读取最新结果。refreshVersion 可查询失效进度，失败任务由后台重试。

## 广告机

GET /app-api/system/store/advertisement/effective?storeId=1001 使用门店账号登录，服务端核验该账号能访问指定门店。

该接口按门店返回当前生效的广告。后台 /get 按广告 ID 返回编辑详情。

响应的 data 包含 adId、imageUrl、type、lastPublishedAt、defaultFlag 和 version，图片字段只有 imageUrl。type 为 0 时直接展示图片。type 为 1 时 imageUrl 是上传的广告底图，设备可从 GET /app-api/system/DC/store/getInfo?id=1001 返回的 storeQrcodeImage 取门店点餐码，叠加在图片中央。最新广告需叠加二维码而门店缺码时，返回 type 为 0 的默认图。后台预览可以依据 QR_OVERLAY_CENTER 或 IMAGE 渲染，并提示门店缺码。

广告图使用独立 Redis 缓存，由广告机接口读取。每实例最多同时处理两个广告读取任务，无排队，最多等待 150 毫秒。繁忙时接口可返回空数据，设备可继续使用上次成功取到的图片。
