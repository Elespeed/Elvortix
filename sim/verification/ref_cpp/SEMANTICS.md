# GPU v1 定点参考渲染器

本目录的 C++17 模型按命令更新线性平面，并直接按坐标计算每个片元。倒数表读取冻结基线的 `recip_area_init.hex` 和 `recip_q_init.hex`。构建只需要 C++17 标准库，运行也需要这两份 ROM 文件。

## 构建与运行

从仓库根目录在 WSL 执行以下命令。Windows Git 工作树的 Git 元数据路径若无法在 WSL 中解析，可以在 PowerShell 获取 `git rev-parse HEAD`，再给 Make 传入 `GIT_SHA=<提交 SHA>`。重新编译可加 `-B`。独立编译用 `g++ -std=c++17 -O2 main.cpp renderer.cpp -o gpu_ref_cpp`。无法获取 Git SHA 时，构建在结果元数据中写入 40 个零。

~~~sh
make -C sim/verification/ref_cpp test
ref=sim/verification/ref_cpp/gpu_ref_cpp
"$ref" --scene sim/verification/spec/sample_scene_v1.json --out-dir /tmp/gpu-ref
"$ref" --compare /tmp/gpu-ref /tmp/gpu-ref --frames 1
~~~

`--hex-dir <目录>` 覆盖默认的 `rtl/gpu_pico/components/rasterizer`。比较器按数值帧 ID、RGB565、Z16、RGB332、行优先像素的次序报告第一个差异。RGB565 和 Z16 必须同时存在，RGB332 可在两边同时省略。文件尺寸必须准确，每个不同像素计一次，各平面独立统计。`--frames N` 指定目录中应有的帧 ID 数，ID 可以不连续。`--out <diff.json>` 同时写入比较 JSON。有像素差异时退出码为 1。输入、文件或命令错误时退出码为 2。

## 命令与平面

- 初始前页为 0。颜色分两张 320×240 RGB565 页，深度为一张共享 320×240 Z16 平面，初始全为零。当前后页为渲染目标。`CLEAR` 可独立清后页颜色和共享 Z16，至少启用一项。Z16 清零表示 Reverse-Z 的远端。
- `flush` 对同步执行的模型无额外作用。`check_surface` 是无副作用观察点。每个场景帧最后一条命令必须是 `present`。它交替翻转两页，并输出新前页和共享深度快照。
- 输出为行优先二进制。RGB565 和 Z16 均使用 16 位小端。`check_video=true` 时另输出 640×480 RGB332。每个源像素复制到 2×2 位置。RGB332 提取 RGB565 的 `[15:13]`、`[10:8]` 和 `[4:3]`。CRC32 使用反射多项式 `0xedb88320`，初始值和最终异或均为 `0xffffffff`。视频平面缺省时 CRC 字段为 `null`。
- 场景 v1 接受 `draw_triangle`、`set_render_mode`、`set_combiner`、`set_texture`（也接受 `set_tex0_cfg`）、`set_const_color`、`raw`、`upload_checker`、`clear`、`flush`、`check_surface` 和 `present`。整数支持 JSON 十进制和带 `0x` 前缀的字符串，S/T 支持负十进制 JSON 数字。顶层 `textures` 可列出 `kind=checker, phase=0/1`，并在帧命令前执行。
- RAW 写支持 COLOR `00`、ST0 `01`、顶点 `06/07/08`、TEX0 `10`、PALETTE0/1 `12/13`、组合器 `18`、常量颜色 `19`、RENDER_MODE `30`、固定表面的 FB_CONFIG `40`、MEM_ADDR/DATA `70/71`。RAW JSON 使用 `reg` 和 `value`（也接受 `data`）。COLOR 高 32 位为第一颜色，低 32 位为第二颜色，两者均为 RGBA8888。ST0 低 32 位的高半字为 S，低半字为 T。顶点写按低位到高位排列 X/Y/Z/Q，缓冲位置模 3 前进。KICK_012 发射缓冲顶点 0、1 和当前顶点。KICK_021 交换后两项。高层顶点的可选 `rgba1` 默认 `0x000000ff`，与共享场景转换器一致。
- 支持的 RENDER_MODE 位为 GOURAUD[0]、Z_TEST[2]、Z_WRITE[3]、COLOR_WRITE[4]、DITHER[10] 和 Z_COMPARE[15:13]。Z_TEST 禁用时直接通过，通过时分别按 Z_WRITE 和 COLOR_WRITE 发射写入。深度比较编码 0～7 依次为 LESS、LEQUAL、EQUAL、GEQUAL、GREATER、NOTEQUAL、ALWAYS、NEVER，按无符号 16 位比较。AXI 顶层在 Z_TEST 启用时仅接受 2、3、4、7，本工具为核心参考额外实现其余四项。
- 参考模型始终保留共享深度并读写后页。协议计数、渲染周期和视频时序差异为零，对应样例结果中的字段。时钟和反压元数据不改变渲染值。

## 覆盖与内插

- 顶点 X/Y 是 16 位无符号 Q12.4。主机界限为 X<8192、Y<4096。超限报 BAD_CMD。取 `[13:4]` 得到整数顶点。边函数为 `(bx-ax)(y-ay)-(by-ay)(x-ax)`，以整数像素为采样点。面积和边系数分别容纳于 22 位和 11 位有符号整数。正面积使用三边 ≥0，负面积使用三边 ≤0。共享边包含在两个三角形中，面积零直接跳过。包围盒限制在 512×256 逻辑表面，遍历再限制到 320×240 可见区。
- 令 `L=CLZ22(abs(area))`。左移 `L` 后按 [20:12] 查找 512 项 ROM，用 [11:3] 作插值小数。ROM 低 18 位为种子，高 18 位为差值。倒数尾数为 `seed-floor(delta*frac/512)`。
- 对任一属性 `f`，X 导数分子为 `(f1-f0)*(y2-y0)-(f2-f0)*(y1-y0)`，Y 分子为 `(f2-f0)*(x1-x0)-(f1-f0)*(x2-x0)`。乘倒数尾数，保留有符号低 47 位。算术右移 `22-L` 后进行绕序符号修正，取低 32 位。负数算术右移向负无穷取整。CW 先右移后取反，导数与同一三角形的 CCW 提交可相差一个最低位。
- 包围盒原点值为 `f0*65536+dx*(xmin-x0)+dy*(ymin-y0)`，低 32 位。Z 和 Q 原值无符号 16 位，S/T 原值有符号 16 位。Z/S/T/Q 的累加均按低 32 位回绕，取 [31:16]。Z、Q 的提取结果按无符号解释，S/T 按有符号解释。Z 不因累加器的符号位而钳位。
- RGBA8888 每通道单独计算。原点取 [31:8]，保留 24 位 signed。X/Y 导数取 [23:8]，保留 16 位 signed。原点加偏移乘导数后保留低 24 位，向下取整除以 512 后钳位至 [0,127]，等效于负值清零、正溢出取 127、正常取 [15:9]。GOURAUD=0 使用第一个提交顶点的两组颜色，仍插值 Z/S/T/Q。冻结 RTL 的 GOURAUD 位未接入光栅器，因此非恒定顶点颜色的平面着色是软件扩展。

## 纹理

- 纹理存储地址以 16 位半字计。`[0xc0000,0xc8000)` 为索引数据，`[0xc8000,0xc9000)` 为调色板数据。MEM_ADDR 写入 64 位字地址，每次 MEM_DATA 写入从低位开始的四个连续半字，再自增一个 64 位字地址。TEX0 和 PALETTE 寄存器的基址字段以 256 半字为单位。
- TEX0 的宽、高为 `2^log2`，冻结 AXI 范围为 log2=1～9。使能位为 0 时采样返回不透明白色，即四通道均为 128。使能位为 1 时要求索引块在索引区内，对应调色板槽已执行加载。
- 对 Q[31:16] 的无符号值作 32 位 CLZ。归一化数的 [30:21] 为 1024 项 ROM 的索引，[20:13] 为插值小数。相邻种子相减，末项的相邻值取自身。减去向下截断的 `delta*frac/256`，再左移 CLZ 并右移 23，饱和至 `0x1ffff`（UQ7.10）。Q=0 时倒数为 0。实际缩放使裸 Q=32768 对应倒数 1024。S/T 的有符号高半字乘此倒数，保留乘积 [25:10] 作为 signed Q4.12。
- 每轴以 `floor(uv * size / 4096)` 得到 apparent 坐标。REPEAT 为对尺寸的欧氏取模。CLAMP 饱和到边界。MIRROR 以两倍尺寸取模，后半段反射。低位 `{v[0],u[0]}` 选象限，其余位 `u/2,v/2` 选 8 位索引。索引按 4×4 小块保存，每块 16 字节，块内行优先，每行块数为 `max(1, apparent_width/8)`。
- PALETTE_LOAD 在指定槽保存当前显存内容的独立副本。每项有 4 个 RGBA8888 象限，地址依次存 R/G、B/A 半字，R/B 分别为各半字低字节。每个 8 位通道转为 `(c+(c>>7))>>1`，255 恰为 128。UPLOAD_CHECKER 上传 16×16 apparent 纹理至 `0xc0000`，索引为 `1+((iu XOR iv XOR phase)&1)`，调色板槽 0 的索引 1、2 的四个象限分别为红/绿/蓝/白和绿/蓝/白/红。

## 组合器与 RGB565

- 两轮均按每个颜色和 alpha 通道执行 `(A−B)*C+D`。A−B 是 12 位有符号，乘 11 位 Q4.7 后取 [17:7] 回到 11 位有符号，最后加 D 并钳位到 [0,128]。两轮各占 32 位，按低位到高位各有四个 RGB 选择器和四个 alpha 选择器，顺序为 A/B/C/D。
- 普通选择器 0/1/3/4/5/6/7/8/9 依次为 COMBINED、TEX0、SHADE0、CONST0、CONST1、ONE、ZERO、SHADE1、DST_COLOR。RGB C 插槽的扩展选择器 8/10/11/12/13/14 分别为 TEX0_ALPHA、SHADE0_ALPHA、CONST0_ALPHA、COMBINED_ALPHA、SHADE1、SHADE1_ALPHA。第一轮 COMBINED 和 DST_COLOR 为零。第二轮从第一轮取 COMBINED，从后页取 DST_COLOR。DST 的 5 位通道提升为 `4*c+(c>>3)+(c>>4)`，6 位绿色为 `2*c+2*(c>>5)`，alpha 恒为 128。常量颜色各 32 位从低到高为 R/G/B/A，每通道取 [7:1]。
- Dither 按坐标低两位查取 4×4 Bayer 序号，行依次为 `0 8 2 10`、`12 4 14 6`、`3 11 1 9`、`15 7 13 5`。R/B 加序号右移 2，G 加序号右移 3。禁用时偏移为零。钳位到 [0,128] 后，用 `(255*c+64)>>7` 转为 8 位，再取 R[7:3]、G[7:2] 和 B[7:3]。

## 范围边界

未识别的操作、寄存器、选择器和保留模式位会给出明确错误。当前范围不含 AXI 读写握手与反压、故障注入、缓存可见性与延迟、扫描同步时序、深度范围和剪裁寄存器、模板遮罩、剔除、alpha test、矩形顶点、TEX1、Octahedral wrap、mipmapping、非最近邻过滤或任意表面地址。对启用的纹理建议按 v1 路径先上传，再加载调色板并配置 TEX0。硬件绕过上传顺序或依赖陈旧缓存的向量超出模型范围。
