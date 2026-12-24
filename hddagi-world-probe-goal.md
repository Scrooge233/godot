# HDDAGI World Probe 改造目标

将当前 dense、5×5 方向图的 World Probe 改成两层结构：

```text
Dense SH2：规则网格上的低频世界辐射缓存
Active WP：固定容量的高频方向辐射缓存
```

## Dense SH2

- 每级沿用当前 HDDAGI/HDDA cascade 的空间范围、cell size、滚动和 cascade 数量。
- 每 4×4×4 个 voxel 放置一个 Dense Probe，间距为当前级 cell size 的 4 倍。
- Dense Probe 保持完整规则网格存储，不做表面稀疏化。
- 每个 Dense Probe 存储 SH2 的 RGB 系数、有效状态和累积权重。
- 使用随机或分层球面方向采样，跨帧将射线 radiance 投影并累积到 SH2。
- Dense Probe 更新使用 round-robin / priority queue，每个 cascade 每帧只更新有限数量的 probe，不对屏幕外 Dense Probe 全量追踪。
- 每个 Dense Probe 每次更新使用可配置数量的随机方向射线，默认 **4 根**。
- Dense SH2 提供低频 diffuse radiance、Active Probe 初始化值和 Active 缺失时的 fallback。
- voxel 的 `bounce_feedback` 改为从 Dense SH2 获取 diffuse irradiance。

## Active WP

- 建立固定容量为 **16,384 slots** 的 Active Probe atlas。
- 每个 Active Probe 使用固定 **16×16 世界方向 bin**。
- Active atlas 是单张物理 texture；方向分辨率和 slot 容量共同决定 texture 尺寸，不能作为彼此独立的运行时设置。此版本固定为 `16×16 × 16,384`。
- 每个 cascade 每帧最多更新 **64 个 Active Probe**；各 cascade 独立计数，不能让某一层占用其他层的更新预算。
- Active Probe 更新按优先级队列执行：当前 SP 请求、近 cascade、geometry proximity 和等待时间优先。
- 每个方向存储：
  - directional radiance；
  - packed hit cache：valid、hit/miss、hit cell、hit cascade、cascade exit axis；
  - hit region version。
- 不再使用当前 WP 的 5×5 方向图和 12 槽 Ring history。
- Active Probe 候选来自现有 camera visibility、geometry proximity、SP 请求和必要的 probe halo。
- 使用 slot indirection 管理 Dense Probe 与 Active Probe 的对应关系。
- Active Probe 进入 atlas 时，用对应 Dense SH2 初始化 16×16 radiance。
- Active Probe 更新时，同一批射线同时更新：
  - Active 的 16×16 directional radiance；
  - 对应 Dense Probe 的 SH2 系数。
- `16×16` 是 Active atlas 的存储方向分辨率，不代表每次更新追踪 256 根射线。每次 Active Probe 更新只追踪有限方向，默认 **16 根**；方向按 round-robin、历史有效性和 incoming-light importance 选择，未追踪方向保留已有 radiance 和 hit cache。
- Active 期间停止该位置独立的 Dense 随机采样；Active 退出后保留同步完成的 Dense SH2。
- Active atlas 用于高频方向光照、SP 的世界方向查询和远场 radiance；没有 Active 数据时回退 Dense SH2。

## HDDAGI 设置

将以下更新参数作为运行时设置加入 `rendering/global_illumination/hddagi`：

```text
world_probe_dense_updates_per_cascade = 64
world_probe_dense_rays_per_update = 4
world_probe_active_rays_per_update = 16
world_probe_active_updates_per_cascade = 64
```

- `world_probe_dense_updates_per_cascade`：每个 cascade 每帧允许更新的 Dense Probe 数量。
- `world_probe_dense_rays_per_update`：每个 Dense Probe 单次 SH 更新使用的射线数量。
- `world_probe_active_rays_per_update`：每个 Active Probe 单次更新追踪的方向数量；不改变 `16×16` atlas 的存储分辨率。
- `world_probe_active_updates_per_cascade`：每个 cascade 每帧允许更新的 Active Probe 数量。

## 数据流

```text
voxel / screen / sky trace
          │
          ├── Dense SH2：低频累积
          │
          └── Active 16×16：高频方向累积

Dense SH2 ──→ Active Probe 初始化
Dense SH2 ──→ voxel bounce_feedback
Active WP ──→ SP 世界方向查询 / 远场 radiance
Dense SH2 ──→ Active 缺失时 fallback
```

## 资源迁移

- 移除旧的 5×5 specular、diffuse、filtered diffuse 方向缓存。
- 移除旧的 12 槽 hit cache、hit-cache version 和 moving-average history。
- 保留并复用现有 cascade、世界坐标滚动、voxel HDDA 和 screen/voxel/sky trace 路径。
- 将所有 WP diffuse、specular、CDF guide、voxel feedback 和 debug view 消费者接入 Dense SH2 或 Active atlas。
