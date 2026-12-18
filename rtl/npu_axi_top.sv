// ============================================================================
// npu_axi_top.sv 鈥斺€?M2 Phase 1锛氱粰 M1 鎿嶄綔鏁?fabric + M0 闃靛垪濂椾竴灞?AXI4-Lite 澶栬
//
// 鐩爣锛坉ocs/m2-plan.md锛夛細璁?host锛堜豢鐪?/ JTAG xsdb / Linux /dev/mem / 灏嗘潵 DMA锛夎兘鎶?// A銆乄 鍐欒繘鏉ワ紝璧蜂竴娆″杺鍏ワ紝鍐嶆妸 C 璇诲洖鍘?鈥斺€?鐢ㄦ潵鍦ㄧ涓婂仛 bit-exact 瀵规媿銆?//
// 鏃堕挓锛氬崟鏃堕挓鍩燂紝s_axi_aclk = PS 鐨?FCLK_CLK0 = 闃靛垪鏃堕挓锛圥hase 1 涓嶅仛璺ㄦ椂閽燂級銆?// AXI锛氬崟绗斿湪閫旂殑 AXI4-Lite 浠庣锛屽啓閫氶亾鐢?Xilinx 妯℃澘鐨?aw_en 鎻℃墜锛堜笉瑕佽嚜宸卞彂鏄庯紝
//      鍚﹀垯浼氬嚭鐜?awready/wready 浜掗攣鎶?bvalid 鍗℃锛夈€?//
// 涓変釜鏁版嵁绐楃殑鐢ㄦ硶锛堝瘎瀛樺櫒鍥捐 docs/m2-plan.md 搂3.1锛夛細
//   A锛氬厛鍐?R_A_BANK锛? 閫昏緫琛?m锛夊拰 R_A_PAGE锛屽啀瀵瑰悓涓€ bank 杩炲啓 (R_A_LO, R_A_HI)锛?//      姣忓啓涓€绗?R_A_HI 鎻愪氦涓€涓?64bit beat锛坘 鏂瑰悜 8 瀛楄妭锛夛紝鎻愪氦鍚?R_A_WOFF 鑷銆?//      鎵€浠ヤ竴琛岀殑 K/8 涓?beat = 1 娆?bank 璁剧疆 + K/4 娆″啓銆?//   W锛氬啓 R_W_K / R_W_OFF 鍚庤繛鍐?(R_W_LO, R_W_HI)锛涙彁浜ゅ悗 R_W_OFF 鑷锛岀炕杩?WB/8-1
//      灏卞洖 0 骞惰 R_W_K 鑷 鈥斺€?浜庢槸 W 鍙互"璁句竴娆?K锛屼竴璺啓瀹?銆?//   C锛歊_C_OFF 鏄?32bit 瀛楃储寮曪紱R_C_DATA 璇诲畠锛堜笉鏀癸級锛孯_C_AUTO 璇诲畠骞惰嚜澧炪€?//
// 涓€娆¤繍琛岋紙R_CTRL.start锛夌殑璇箟锛?//   闃靛垪澶嶄綅 4 鎷?鈫?cfg_start 鍠?K 姝?鈫?绛?feed_done 鍐嶇瓑娴佹按 8 鎷?//   鈫?16 娆?drain锛堟瘡娆¤剦鍐蹭竴鎷?o_rd_en 骞舵妸 192 涓?lane 鎶撹繘鎹曡幏瀵勫瓨鍣級
//   鈫?姣忓垪 192 涓?lane 鍒?12 鎷嶃€佹瘡鎷?16 瀛楀啓鍏?C 缂撳啿 鈫?STATUS.done=1銆?//   鍐嶆 start 浼氶噸鏂板浣嶉樀鍒楋紙C 缂撳啿琚暣鍧楅噸鍐欙級銆?//
// 涓轰粈涔?drain 蹇呴』"鑴夊啿涓€鎷?+ 瀹藉啓"锛堜笉鏄伔鎳掞紝鏄?RTL 閫肩殑锛夛細
//   * pe_tile 鐨?drain 璁℃暟鍣?dcnt 鍙湪 rst_n 娓?鈫?**涓€娆″浣嶅彧鑳?drain 涓€杞?16 鎷?*锛?//   * 閭?16 鎷嶉噷姣忔媿鍚屾椂缁欏嚭 192 涓?lane锛? tile 脳 32 琛岋級锛屽崟鍙?RAM 鍐欎笉杩涘幓锛?//   * o_psum 鏄瘎瀛樿緭鍑恒€佷笖 o_rd_en 鎷変綆鏃朵繚鎸?鈫?鎵€浠ュ彲浠?鑴夊啿涓€鎷嶆嬁鍒颁竴鍒楋紝
//     鐒跺悗鍒嗘媿鎼蛋"銆?//
// C 缂撳啿甯冨眬锛?026-12-10 鏀癸級锛氬唴閮ㄦ槸 drain-major 鐨?16 bank 瀹?RAM锛?// 涓€鍒?j 鐨?192 涓?lane 瀛樺湪 idx = j*12 + g锛坓=ser_k/16锛夛紝bank = ser_k%16锛?// 姣忔媿鎶婂悓涓€ g 鐨?16 涓?lane 骞舵帓鍐欏叆銆傚閮?R_C_OFF 浠嶆槸琛屼富搴?// 锛坢*48+n锛夛紝璇诲洖鏃剁粍鍚堟崲绠楁垚 (bank, idx)锛屾墍浠ラ┍鍔?娴嬭瘯鑴氭湰涓嶇敤鏀广€?// 涓€杞?drain 浠?16*(1+1+1+192)=3120 鎷嶉檷鍒?16*(1+1+1+12)=240 鎷嶃€?// ============================================================================
`timescale 1ns/1ps

module npu_axi_top #(
    parameter int  TILE    = 16,
    parameter int  ACC_W   = 32,
    parameter int  R_TILES = 2,
    parameter int  C_TILES = 3,
    parameter bit  PACK    = 1'b1,
    parameter int  K_BYTES = 2048,     // abuf/wbuf 鐨?k 娣卞害锛堝瓧鑺傦級
    parameter int  W_PAGES = 4,        // V4.0: 权重缓存 = W_PAGES*K_BYTES 个 step
    parameter bit  WITH_VUNIT = 1'b1,
    parameter bit  WITH_IM2COL = 1'b1, // V4.2 im2col: RTL+sim done; off by default (40 KB BRAM congests the array at 200 MHz)  // V4.1 7-stage vector pipe, OOC WNS +0.555 ns @ 200 MHz
    parameter int  AXI_AW  = 12       // AXI4-Lite 鍦板潃瀹藉害锛? KB 瓒冲锛?
) (
    input  logic                    s_axi_aclk,
    input  logic                    s_axi_aresetn,

    input  logic [AXI_AW-1:0]       s_axi_awaddr,
    input  logic [2:0]              s_axi_awprot,
    input  logic                    s_axi_awvalid,
    output logic                    s_axi_awready,

    input  logic [31:0]             s_axi_wdata,
    input  logic [3:0]              s_axi_wstrb,
    input  logic                    s_axi_wvalid,
    output logic                    s_axi_wready,

    output logic [1:0]              s_axi_bresp,
    output logic                    s_axi_bvalid,
    input  logic                    s_axi_bready,

    input  logic [AXI_AW-1:0]       s_axi_araddr,
    input  logic [2:0]              s_axi_arprot,
    input  logic                    s_axi_arvalid,
    output logic                    s_axi_arready,

    output logic [31:0]             s_axi_rdata,
    output logic [1:0]              s_axi_rresp,
    output logic                    s_axi_rvalid,
    input  logic                    s_axi_rready,

    // ---- AXI4 主口（DMA -> MIG，256bit / ID3，V2）--------------------------
    output logic [31:0]             m_axi_awaddr,
    output logic [1:0]              m_axi_awid,
    output logic [7:0]              m_axi_awlen,
    output logic [2:0]              m_axi_awsize,
    output logic [1:0]              m_axi_awburst,
    output logic                    m_axi_awlock,
    output logic [3:0]              m_axi_awcache,
    output logic [2:0]              m_axi_awprot,
    output logic [3:0]              m_axi_awqos,
    output logic [3:0]              m_axi_awregion,
    output logic                    m_axi_awvalid,
    input  logic                    m_axi_awready,

    output logic [255:0]            m_axi_wdata,
    output logic [31:0]             m_axi_wstrb,
    output logic                    m_axi_wlast,
    output logic                    m_axi_wvalid,
    input  logic                    m_axi_wready,

    input  logic [1:0]              m_axi_bid,
    input  logic [1:0]              m_axi_bresp,
    input  logic                    m_axi_bvalid,
    output logic                    m_axi_bready,

    output logic [31:0]             m_axi_araddr,
    output logic [1:0]              m_axi_arid,
    output logic [7:0]              m_axi_arlen,
    output logic [2:0]              m_axi_arsize,
    output logic [1:0]              m_axi_arburst,
    output logic                    m_axi_arlock,
    output logic [3:0]              m_axi_arcache,
    output logic [2:0]              m_axi_arprot,
    output logic [3:0]              m_axi_arqos,
    output logic [3:0]              m_axi_arregion,
    output logic                    m_axi_arvalid,
    input  logic                    m_axi_arready,

    input  logic [1:0]              m_axi_rid,
    input  logic [255:0]            m_axi_rdata,
    input  logic [1:0]              m_axi_rresp,
    input  logic                    m_axi_rlast,
    input  logic                    m_axi_rvalid,
    output logic                    m_axi_rready
);

    // ---------------------------------------------------------------- 娲剧敓灏哄
    localparam int PB   = PACK ? 2 : 1;
    localparam int NB   = R_TILES * TILE * PB;          // 閫昏緫琛屾暟锛圥ACK=1 -> 64锛?
    localparam int WB   = C_TILES * TILE;               // 杈撳嚭鍒楁暟锛?8锛?
    localparam int NT   = R_TILES * C_TILES;            // tile 鏁帮紙6锛?
    localparam int PW   = PB * TILE * ACC_W;            // 姣忎釜 tile 鐨?drain 浣嶅
    localparam int TPB  = PB * TILE;                    // 姣忎釜 tile 鐨勯€昏緫琛屾暟锛?2锛?
    localparam int AT   = PB * TILE * 8;                // 姣忎釜 tile 鐨?A 浣嶅
    localparam int WT   = TILE * 8;                     // 姣忎釜 tile 鐨?W 浣嶅
    localparam int NW   = K_BYTES / 8;                  // 姣忎釜 bank 鐨?64bit 瀛楁暟
    localparam int WB_B = WB / 8;                       // 涓€涓?k 鐨勬潈閲?beat 鏁帮紙6锛?
    localparam int CWRD = NB * WB;                      // C 瀛楁暟锛?072锛?
    localparam int ARW  = $clog2(NB);
    localparam int AWW  = $clog2(NW);
    localparam int KRW  = $clog2(K_BYTES);
    localparam int WCW  = $clog2(W_PAGES*K_BYTES);   // 权重缓存 step 地址宽度
    localparam int WSTEP= W_PAGES*K_BYTES;           // 缓存总 step 数
    localparam int CRW  = $clog2(CWRD);
    localparam int DW   = 16 * ACC_W;                   // 涓€鎷嶅啓 16 涓?lane
    localparam int SGRP = (NT * TPB) / 16;              // 姣忓垪鎼?12 鎷嶏紙192/16锛?
    localparam int SGRW = $clog2(SGRP);                 // 4 bit

    localparam int CWD  = TILE * SGRP;                  // 姣?bank 娣卞害锛?92 瀛楋紝0..191锛?
    // ---------------------------------------------------------------- 瀵勫瓨鍣ㄥ湴鍧€
    localparam logic [AXI_AW-1:0] A_ID        = 12'h000;
    localparam logic [AXI_AW-1:0] A_CTRL      = 12'h004;
    localparam logic [AXI_AW-1:0] A_STATUS    = 12'h008;
    localparam logic [AXI_AW-1:0] A_K         = 12'h00C;
    localparam logic [AXI_AW-1:0] A_PAGE      = 12'h010;
    localparam logic [AXI_AW-1:0] A_CNT_KSTEP = 12'h014;
    localparam logic [AXI_AW-1:0] A_CNT_STALL = 12'h018;
    localparam logic [AXI_AW-1:0] A_OP_LO     = 12'h01C;
    localparam logic [AXI_AW-1:0] A_OP_HI     = 12'h020;
    localparam logic [AXI_AW-1:0] A_MAC_CYC   = 12'h024;
    localparam logic [AXI_AW-1:0] A_CYCLE     = 12'h028;
    localparam logic [AXI_AW-1:0] A_FSTALL    = 12'h02C;   // debug锛氬己鍒?stall
    localparam logic [AXI_AW-1:0] A_DRAIN_J   = 12'h030;   // debug锛氬綋鍓?drain 鍒?
    localparam logic [AXI_AW-1:0] A_RUN_CYC   = 12'h034;   // 鍗曡疆鍛ㄦ湡锛坰tart鈫抎one锛岀‖浠堕攣瀛橈級
    localparam logic [AXI_AW-1:0] A_QUANT_CTRL= 12'h038;   // [0] en [1] relu (shift fixed 22)
    localparam logic [AXI_AW-1:0] A_PERF_CYCLE = 12'h140;
    localparam logic [AXI_AW-1:0] A_PERF_MAC   = 12'h144;
    localparam logic [AXI_AW-1:0] A_PERF_OP_LO = 12'h148;
    localparam logic [AXI_AW-1:0] A_PERF_OP_HI = 12'h14C;
    localparam int QSH = 22;
    localparam logic [11:0] Q_TBL_BASE = 12'h200;          // 48ch x 8B: +0 mul, +4 add
    localparam logic [AXI_AW-1:0] A_A_BANK    = 12'h100;
    localparam logic [AXI_AW-1:0] A_A_WOFF    = 12'h104;
    localparam logic [AXI_AW-1:0] A_A_LO      = 12'h108;
    localparam logic [AXI_AW-1:0] A_A_HI      = 12'h10C;
    localparam logic [AXI_AW-1:0] A_A_PAGE    = 12'h110;
    localparam logic [AXI_AW-1:0] A_W_K       = 12'h114;
    localparam logic [AXI_AW-1:0] A_W_OFF     = 12'h118;
    localparam logic [AXI_AW-1:0] A_W_LO      = 12'h11C;
    localparam logic [AXI_AW-1:0] A_W_HI      = 12'h120;
    localparam logic [AXI_AW-1:0] A_C_OFF     = 12'h124;
    localparam logic [AXI_AW-1:0] A_C_DATA    = 12'h128;
    localparam logic [AXI_AW-1:0] A_C_AUTO    = 12'h12C;
    // ---- DMA 瀵勫瓨鍣紙0x040 璧凤紝閬垮紑鍘熸湁 0x000..0x034 涓庡啓绐楀彛 0x100..锛?---
    localparam logic [AXI_AW-1:0] A_DMA_CTRL  = 12'h040;   // [0] start锛堣嚜娓咃級
    localparam logic [AXI_AW-1:0] A_DMA_STATUS= 12'h044;   // [0]busy [1]done [2]err [19:16]state
    localparam logic [AXI_AW-1:0] A_DMA_A     = 12'h048;   // A 鍩哄湴鍧€锛堝瓧鑺傦級
    localparam logic [AXI_AW-1:0] A_DMA_W     = 12'h04C;   // W 鍩哄湴鍧€锛堝瓧鑺傦級
    localparam logic [AXI_AW-1:0] A_DMA_C     = 12'h050;   // C 鍩哄湴鍧€锛堝瓧鑺傦級
    localparam logic [AXI_AW-1:0] A_DMA_CYC   = 12'h054;   // 浠?GO 鍒?C 鍥炲啓瀹屾垚
    localparam logic [AXI_AW-1:0] A_DMA_CALC  = 12'h058;
    localparam logic [AXI_AW-1:0] A_W_BASE    = 12'h05C;   // V4.0: 权重缓存基址（step）
    localparam logic [AXI_AW-1:0] A_CPOST     = 12'h060;   // V4.1: [0]relu [5:1]shift   // 闃靛垪璁＄畻鎷嶆暟
    localparam logic [AXI_AW-1:0] A_W_CACHE   = 12'h064;   // RO: 缓存总 step 数

    localparam logic [31:0] ID_VALUE = 32'h4E50_5531;      // "NPU1"

    // ---------------------------------------------------------------- 澶嶄綅
    logic          core_rst_n;          // feeder + 鏈枃浠?FSM
    logic          start_rst_reg;       // S_RST 鏈熼棿鎷変綆闃靛垪澶嶄綅
    logic          soft_rst_pulse;
    logic          arr_rst_n;           // 缁?m0_top 鐨?pl_rst_n
    assign core_rst_n = s_axi_aresetn & ~soft_rst_pulse;
    assign arr_rst_n  = core_rst_n & ~start_rst_reg;

    // ============================================================ AXI4-Lite 鍐欓€氶亾
    // AW / W 涓や釜閫氶亾**鍚勮嚜鐙珛**鎻℃墜锛氳皝鍏堝埌閮借锛屼袱鏍烽兘鍒伴綈鎵嶅洖 BRESP銆?
    //
    // 涓嶈兘鐓ф妱 Xilinx axi_lite_slave 妯℃澘鐨?AWVALID 涓?WVALID 蹇呴』鍚屾媿"鏉′欢锛?
    // axi_interconnect锛圓XI-Lite 妯″紡锛変細鎶?AW 鍜?W 鎷嗗埌涓嶅悓鎷嶏紝妯℃澘鐨?
    // awready_q / wready_q 鍚勫彧楂?1 鎷嶄笖浠庝笉鍚屾椂楂?-> BVALID 姘歌繙涓嶆潵銆?
    // 2026-10-20 瀹炴祴锛氳 R_ID 姝ｅ父锛岀涓€娆?mwr锛圧_A_BANK锛夊氨鎸傛 A9 鐨?AXI 鍙ｏ紝
    // 涓插彛鍚屾椂澶辫仈锛堣 docs/m2-report.md 闂 #12锛夈€傛湰鍐欐硶瀵逛袱绉嶆椂搴忛兘鎴愮珛銆?
    logic                  aw_have, w_have, bvalid_q;
    logic [AXI_AW-1:0]     awaddr_q;
    logic [31:0]           wdata_q;
    logic                  wr_hs;

    assign s_axi_awready = ~aw_have & ~bvalid_q;   // 鎵嬩笂涓€绗斿湴鍧€/鏁版嵁娌￠綈灏变笉鏀舵柊鐨?
    assign s_axi_wready  = ~w_have  & ~bvalid_q;
    assign s_axi_bvalid  = bvalid_q;
    assign s_axi_bresp   = 2'b00;
    assign wr_hs         = aw_have & w_have & ~bvalid_q;

    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            aw_have  <= 1'b0;
            w_have   <= 1'b0;
            bvalid_q <= 1'b0;
            awaddr_q <= '0;
            wdata_q  <= '0;
        end else begin
            if (s_axi_awvalid && s_axi_awready) begin
                aw_have  <= 1'b1;
                awaddr_q <= s_axi_awaddr;
            end
            if (s_axi_wvalid && s_axi_wready) begin
                w_have  <= 1'b1;
                wdata_q <= s_axi_wdata;
            end
            if (wr_hs) begin                       // 涓ゆ牱榻愪簡锛氭墽琛屽啓銆佸洖 BRESP
                aw_have  <= 1'b0;
                w_have   <= 1'b0;
                bvalid_q <= 1'b1;
            end else if (bvalid_q && s_axi_bready) begin
                bvalid_q <= 1'b0;
            end
        end
    end

    // ============================================================ 閰嶇疆瀵勫瓨鍣?
    logic [15:0]    r_k;
    logic           r_page, r_a_page;
    logic [WCW-1:0] r_w_base;
    logic           r_cpost_en;
    logic           r_cpost_relu;
    logic [4:0]     r_cpost_shift;
    // V4.3 hardware requant tables (per output channel, shared 16-row drain group)
    logic           r_q_en, r_q_relu;
    (* ram_style = "distributed" *)
    logic signed [17:0] q_mul [0:47];
    (* ram_style = "distributed" *)
    logic signed [31:0] q_add [0:47];
    logic [1:0]     r_force_stall;   // [0]=寮哄埗 stall锛堣皟璇曪級 [1]=鍐呴儴 LFSR stall 鍙戠敓鍣?
    logic [ARW-1:0] r_a_bank;
    logic [AWW-1:0] r_a_woff;
    logic [KRW-1:0] r_w_k;
    logic [2:0]     r_w_off;
    logic [CRW-1:0] r_c_off;
    logic [63:0]    a_stage, w_stage;          // 64bit beat 缁勮锛圠O 鍏堝埌銆丠I 鍚庡埌锛?
    logic           a_commit, w_commit;        // 鍐?HI 鍚庝竴鎷嶏細鎻愪氦缁?abuf/wbuf
    logic           start_pulse;
    logic           c_off_inc;                 // 鑷璇昏剦鍐诧紙鐢辫閫氶亾鍙戯紝瀵勫瓨鍣ㄥ潡鎵ц锛?
    // 鎻愪氦鎷嶏紙鍐?HI 鐨勪笅涓€鎷嶏級瑕佺敤鐨勫湴鍧€锛屽繀椤诲湪 HI 閭ｄ竴鎷嶅氨閿佸瓨锛?
    // 鍥犱负鍚屽湪閭ｄ竴鎷?r_a_woff / r_w_off 涔熷湪鑷锛岀洿鎺ュ紩鐢ㄤ細鏁翠綋宸竴鏍笺€?
    logic [ARW-1:0] a_c_bank;
    logic [AWW-1:0] a_c_woff;
    logic           a_c_page;
    logic [KRW-1:0] w_c_k;
    logic [2:0]     w_c_off;
    // ---- DMA 鎺у埗 ----
    logic [31:0]    dma_a_addr, dma_w_addr, dma_c_addr;
    logic           r_dma_skipw;        // A_DMA_CTRL[1]: skip W load
    logic           dma_start;          // 1 鎷嶈剦鍐诧紙鍐?A_DMA_CTRL[0]锛?
    always_ff @(posedge s_axi_aclk) begin
        if (!core_rst_n) begin
            r_k            <= 16'd0;
            r_page         <= 1'b0;
            r_a_page       <= 1'b0;
            r_w_base       <= '0;
            r_cpost_en     <= 1'b0;
            r_cpost_relu   <= 1'b0;
            r_cpost_shift  <= 5'd0;
            r_q_en         <= 1'b0;
            r_q_relu       <= 1'b0;
            r_a_bank       <= '0;
            r_a_woff       <= '0;
            r_w_k          <= '0;
            r_w_off        <= '0;
            r_c_off        <= '0;
            r_force_stall  <= 2'b00;
            a_stage        <= '0;
            w_stage        <= '0;
            a_commit       <= 1'b0;
            w_commit       <= 1'b0;
            start_pulse    <= 1'b0;
            soft_rst_pulse <= 1'b0;
            a_c_bank       <= '0;
            a_c_woff       <= '0;
            a_c_page       <= 1'b0;
            w_c_k          <= '0;
            w_c_off        <= '0;
            dma_a_addr     <= '0;
            dma_w_addr     <= '0;
            dma_c_addr     <= '0;
            dma_start      <= 1'b0;
            r_dma_skipw    <= 1'b0;
        end else begin
            a_commit       <= 1'b0;            // 鎻愪氦鑴夊啿鍙珮 1 鎷?
            w_commit       <= 1'b0;
            start_pulse    <= 1'b0;
            soft_rst_pulse <= 1'b0;
            dma_start      <= 1'b0;

            // C 鑷璇荤殑鎺ㄨ繘銆傛斁鍦ㄨ繖閲岃€屼笉鏄閫氶亾閲岋紝鏄洜涓?r_c_off 鍙兘鏈?
            // 涓€涓?always 椹卞姩锛坸elab 浼氱洿鎺ユ姤 invalid combination of drivers锛夈€?
            if (c_off_inc)
                r_c_off <= (r_c_off == CWRD[CRW-1:0] - 1'b1) ? '0 : (r_c_off + 1'b1);

            // V4.3 quant table: 0x200..0x37F, 8 bytes/channel (mul then add)
            if (wr_hs && (awaddr_q >= Q_TBL_BASE) && (awaddr_q < Q_TBL_BASE + 12'd384)) begin
                if (awaddr_q[2])
                    q_add[(awaddr_q - Q_TBL_BASE) >> 3] <= $signed(wdata_q);
                else
                    q_mul[(awaddr_q - Q_TBL_BASE) >> 3] <= $signed(wdata_q[17:0]);
            end
            if (wr_hs) begin
                unique case (awaddr_q)
                    A_CTRL: begin
                        if (wdata_q[0]) start_pulse    <= 1'b1;
                        if (wdata_q[1]) soft_rst_pulse <= 1'b1;
                    end
                    A_K:      r_k          <= wdata_q[15:0];
                    A_PAGE:   r_page       <= wdata_q[0];
                    A_W_BASE: r_w_base     <= wdata_q[WCW-1:0];
                    A_CPOST:  {r_cpost_en, r_cpost_relu, r_cpost_shift} <= wdata_q[6:0];
                    A_QUANT_CTRL: begin r_q_en <= wdata_q[0]; r_q_relu <= wdata_q[1]; end
                    A_FSTALL: r_force_stall <= wdata_q[1:0];
                    A_A_BANK: r_a_bank     <= wdata_q[ARW-1:0];
                    A_A_WOFF: r_a_woff     <= wdata_q[AWW-1:0];
                    A_A_PAGE: r_a_page     <= wdata_q[0];
                    A_W_K:    r_w_k        <= wdata_q[KRW-1:0];
                    A_W_OFF:  r_w_off      <= wdata_q[2:0];
                    A_C_OFF:  r_c_off      <= wdata_q[CRW-1:0];
                    A_DMA_CTRL: begin
                        if (wdata_q[0]) dma_start <= 1'b1;
                        r_dma_skipw <= wdata_q[1];
                    end
                    A_DMA_A:  dma_a_addr   <= wdata_q;
                    A_DMA_W:  dma_w_addr   <= wdata_q;
                    A_DMA_C:  dma_c_addr   <= wdata_q;
                    A_A_LO:   a_stage[31:0]  <= wdata_q;
                    A_A_HI: begin
                        a_stage[63:32] <= wdata_q;
                        a_commit       <= 1'b1;
                        a_c_bank       <= r_a_bank;     // 閿佸瓨鎻愪氦鍦板潃锛堣澹版槑澶勬敞閲婏級
                        a_c_woff       <= r_a_woff;
                        a_c_page       <= r_a_page;
                        r_a_woff       <= r_a_woff + 1'b1;      // 鎻愪氦鍚庡瓧鍋忕Щ鑷
                    end
                    A_W_LO:   w_stage[31:0]  <= wdata_q;
                    A_W_HI: begin
                        w_stage[63:32] <= wdata_q;
                        w_commit       <= 1'b1;
                        w_c_k          <= r_w_k;        // 鍚屼笂锛氶攣瀛橈紝鍒敤鑷鍚庣殑鍊?
                        w_c_off        <= r_w_off;
                        if (r_w_off == WB_B[2:0] - 1'b1) begin
                            r_w_off <= 3'd0;
                            r_w_k   <= r_w_k + 1'b1;            // 涓€涓?k 鍐欏畬锛屾崲涓嬩竴涓?
                        end else begin
                            r_w_off <= r_w_off + 1'b1;
                        end
                    end
                    default: ;
                endcase
            end
        end
    end

    // beat = 缁勮濂界殑 a_stage/w_stage锛堟彁浜ゆ媿瀹冧滑宸茬粡瀹屾暣锛屼笉鍐嶄緷璧?wdata_q锛?
    wire [63:0] a_beat = a_stage;
    wire [63:0] w_beat = w_stage;

    // ============================================================ V4.1 向量单元
    // 8 lane x int32，寄存器式单 beat 接口（PS 每次喂 8 个元素）。
    // 地址 0x070..0x0C7；其它地址返回 0xDEADBEEF，保持原读行为。
    // 实例放在文件末尾（araddr_q 在那之后才声明）；v_rd 在这里先声明。
    logic [31:0] vu_rd;
    logic [31:0] im_rd;
    logic        r_i2c_zc;
    // V4.2 inline VU on the C-window read path (read-time post processing)
    wire  [3:0]  vp_op;
    wire  [4:0]  vp_shift;
    wire  [31:0] vp_scalar;
    wire         vp_en;

    // V4.2 inline VU: per-word elementwise post-processing on the C window
    function automatic logic [31:0] vpost_lane(
        input logic [31:0] x,
        input logic [3:0]  op,
        input logic [31:0] sc,
        input logic [4:0]  sh
    );
        logic signed [63:0] p, q;
        logic signed [32:0] s;
        logic               fits;
        case (op)
            4'd0: begin                                   // ADD sat
                s = $signed({x[31], x}) + $signed({sc[31], sc});
                if ((sc[31] == x[31]) && (s[31] != x[31]))
                    vpost_lane = sc[31] ? 32'h8000_0000 : 32'h7FFF_FFFF;
                else
                    vpost_lane = s[31:0];
            end
            // MUL is NOT done here: a 32x32->64 multiply + shift + sat in
            // the C read cycle was 25 levels / -6.7 ns in synthesis.  Use the
            // 8-lane vector unit (register mode) for MUL; read-time post is
            // ADD/RELU/SHIFT only.
            4'd1: vpost_lane = x;
            4'd2: vpost_lane = x[31] ? 32'h0 : x;         // RELU
            4'd3: vpost_lane = $signed(x) >>> sh;         // SHIFT
            default: vpost_lane = x;
        endcase
    endfunction

   // im2col -> abuf zero-copy enable (I_CTRL[1])
    logic [31:0] v_rd;   // assigned at the end (araddr_q is declared later)

    // ============================================================ feeder + 闃靛垪
    logic             feed_busy, feed_done, feed_acc_clr, cfg_start;
    logic [NT*AT-1:0] op_a;              // 姣忎釜 tile 涓€浠芥湰鍦?A 鎬荤嚎
    logic [NT*WT-1:0] op_w;              // 姣忎釜 tile 涓€浠芥湰鍦?W 鎬荤嚎
    logic             op_valid, op_kf, op_kl;
    logic [15:0]      op_k;
    logic [31:0]      cnt_kstep, cnt_stall;
    logic [7:0]       err_flags;
    logic [63:0]      op_count;
    logic [31:0]      mac_active_cycles, cycle_count;
    logic             o_rd_en;
    logic [NT*PW-1:0] o_psum_flat;
    logic [NT*PW-1:0] cap;                      // 涓€鍒?192 涓?lane 鐨勬崟鑾?
    // ---- 鑳屽帇娉ㄥ叆锛堣皟璇曪級锛歊_FSTALL[1] 鎵撳紑鍐呴儴 LFSR ----------------------
    // 涓轰粈涔堜笉鐢ㄦ祴璇曞彴 force/release锛歺sim 閲屾瘡娆?force/release 绾?40 ms锛?
    // 姣忔媿鍋氫竴娆′細鎶婁豢鐪熸嫋鍒颁笉鍙敤锛堝疄娴?81 s 鍙蛋浜嗙害 1000 鎷嶏級銆?
    // 鏀惧湪 RTL 閲岃繕鏈夐澶栧ソ澶勶細鏉夸笂鍐欏悓涓€涓瘎瀛樺櫒浣嶄篃鑳藉鐜拌儗鍘嬨€?
    logic [7:0] stall_lfsr;
    logic [3:0] stall_div;
    logic       stall_auto;
    wire        stall_in_dbg = r_force_stall[0] | (stall_auto & stall_lfsr[0]);

    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            stall_lfsr <= 8'h5A;
            stall_div  <= 4'd0;
            stall_auto <= 1'b0;
        end else begin
            stall_auto <= r_force_stall[1];
            stall_div  <= stall_div + 4'd1;
            if (r_force_stall[1] && cfg_start) begin
                // 姣忔 start 閲嶈绉嶅瓙锛歜it0=1 -> 鐭?K锛? 鎷嶅杺鍏ワ級涔熶竴瀹氳兘韪╁埌
                // stall锛岃儗鍘嬫祴璇曚笉浼氬洜 LFSR 鐩镐綅鑰岀┖杞紙瑙?m2-report 搂6.4锛夈€?
                stall_lfsr <= 8'h5B;
                stall_div  <= 4'd1;   // 涓嬩竴娆＄Щ浣嶆帹鍒?15 鎷嶅悗锛岀煭 K 鐨勫杺鍏ョ獥鍙ｆ暣娈佃惤鍦?bit0=1
            end else if (stall_div == 4'd0) begin
                stall_lfsr <= {stall_lfsr[6:0], stall_lfsr[7] ^ stall_lfsr[5]};
            end
        end
    end

    // ============================================================ DMA 鍐欏彛 mux
    // DMA 杞藉叆鏈熼棿锛坙oad_active锛夌敱 DMA 鐙崰 abuf/wbuf 鍐欏彛锛屽叾浣欐椂闂寸粰涓绘満銆?
    logic         dma_busy, dma_done, dma_error, dma_load, dma_c_sel, dma_run_start;
    logic [31:0]  dma_cyc_q, dma_calc_q;
    logic [3:0]   dma_state;
    logic         dma_a_we4, dma_a_page;
    logic [5:0]   dma_a_bank0;
    logic [7:0]   dma_a_woff;
    logic [255:0] dma_a_data;
    logic [3:0]   dma_w_we4;
    logic [43:0]  dma_w_k4;
    logic [11:0]  dma_w_off4;
    logic [255:0] dma_w_data4;
    logic [7:0]   dma_c_idx;
    logic [511:0] dma_c_drain;

    // 主机 1-wide 写口：DMA 期间关掉
    // V4.2 zero-copy: im2col drives the same 1-wide A write port when
    // r_i2c_zc=1 (mutually exclusive with the host A window).
    wire           ic_a_we;
    wire [5:0]     ic_a_bank;
    wire [7:0]     ic_a_woff;
    wire [63:0]    ic_a_data;
    wire           zc_sel = r_i2c_zc;

    wire           a_wr_en    = zc_sel ? ic_a_we    : (dma_load ? 1'b0 : a_commit);
    wire           a_wr_page  = a_c_page;
    wire [ARW-1:0] a_wr_bank  = zc_sel ? ic_a_bank  : a_c_bank;
    wire [AWW-1:0] a_wr_waddr = zc_sel ? ic_a_woff  : a_c_woff;
    wire [63:0]    a_wr_data  = zc_sel ? ic_a_data  : a_beat;
    wire           w_wr_en    = dma_load ? 1'b0 : w_commit;
    wire [15:0]    w_wr_k     = {{(16-KRW){1'b0}}, w_c_k};
    wire [2:0]     w_wr_off   = w_c_off;
    wire [63:0]    w_wr_data  = w_beat;

    // DMA 4-wide 写口：非 DMA 期间关掉
    wire           a_wr4_en    = dma_load & dma_a_we4;
    wire           a_wr4_page  = dma_a_page;
    wire [5:0]     a_wr4_bank0 = dma_a_bank0;
    wire [7:0]     a_wr4_waddr = dma_a_woff;
    wire [255:0]   a_wr4_data  = dma_a_data;
    wire [3:0]     w_wr4_en    = dma_load ? dma_w_we4 : 4'h0;
    wire [43:0]    w_wr4_k     = dma_w_k4;
    wire [11:0]    w_wr4_off   = dma_w_off4;
    wire [255:0]   w_wr4_data  = dma_w_data4;

    operand_feeder #(
        .N_BANKS(NB), .W_BYTES(WB), .K_BYTES(K_BYTES),
        .TILE(TILE), .PACK(PACK), .R_TILES(R_TILES), .C_TILES(C_TILES),
        .W_PAGES(W_PAGES)
    ) u_feed (
        .clk          (s_axi_aclk),
        .rst_n        (core_rst_n),
        .cfg_start    (cfg_start),
        .cfg_k_len    (r_k),
        .cfg_page     (r_page),
        .w_base       (r_w_base),
        .feed_busy    (feed_busy),
        .feed_done    (feed_done),
        .feed_acc_clr (feed_acc_clr),
        .stall_in     (stall_in_dbg),
        .a_wr_en      (a_wr_en),
        .a_wr_page    (a_wr_page),
        .a_wr_bank    (a_wr_bank),
        .a_wr_waddr   (a_wr_waddr),
        .a_wr_data    (a_wr_data),
        .w_wr_en      (w_wr_en),
        .w_wr_k       (w_wr_k),
        .w_wr_off     (w_wr_off),
        .w_wr_data    (w_wr_data),
        .a_wr4_en     (a_wr4_en),
        .a_wr4_page   (a_wr4_page),
        .a_wr4_bank0  (a_wr4_bank0),
        .a_wr4_waddr  (a_wr4_waddr),
        .a_wr4_data   (a_wr4_data),
        .w_wr4_en     (w_wr4_en),
        .w_wr4_k      (w_wr4_k),
        .w_wr4_off    (w_wr4_off),
        .w_wr4_data   (w_wr4_data),
        .op_a_data    (op_a),
        .op_w_data    (op_w),
        .op_valid     (op_valid),
        .op_k_first   (op_kf),
        .op_k_last    (op_kl),
        .op_k         (op_k),
        .op_ready     (1'b1),                   // M0 闃靛垪渚ф亽 1
        .cnt_kstep    (cnt_kstep),
        .cnt_stall    (cnt_stall)
    );

    m0_top #(.TILE(TILE), .ACC_W(ACC_W), .R_TILES(R_TILES), .C_TILES(C_TILES), .PACK(PACK)) u_arr (
        .pl_clk           (s_axi_aclk),
        .pl_rst_n         (arr_rst_n),
        .a_bus            (op_a),
        .w_bus            (op_w),
        .op_valid         (op_valid),
        .k_first          (op_kf),
        .k_last           (op_kl),
        .acc_clr          (feed_acc_clr),
        .o_rd_en          (o_rd_en),
        .o_psum_flat      (o_psum_flat),
        .err_flags        (err_flags),
        .op_count         (op_count),
        .mac_active_cycles(mac_active_cycles),
        .cycle_count      (cycle_count)
    );

    // ============================================================ 杩愯 FSM
    typedef enum logic [3:0] {
        S_IDLE, S_RST, S_RWAIT, S_START, S_FEED, S_SETTLE, S_PULSE, S_PULSE2,
        S_CAPT, S_SER, S_QFLUSH, S_DONE
    } run_state_e;

    run_state_e       run_state;
    // 涓绘満 R_CTRL.start 涓?DMA 鐨?run_start 閮借兘璧蜂竴杞?
    wire              start_all = start_pulse | dma_run_start;
    logic             o_rd_en_r;        // 娉ㄥ唽鐗?drain 鑴夊啿锛堟媶 run_state -> o_psum CE锛?
    logic             cap_en_r;         // 娉ㄥ唽鐗?cap 瑁呰浇浣胯兘锛堟媶 run_state -> cap CE锛?
    logic [3:0]       rst_cnt, settle_cnt, drain_j, q_wait;
    logic [SGRW-1:0]  ser_g;            // 姣忓垪鐨?16 瀛楃粍鍙凤紙0..11锛?
    logic [31:0]      run_cyc;          // 涓婁竴杞粠闃靛垪澶嶄綅閲婃斁鍒?drain 缁撴潫鐨勬媿鏁?
    logic             cbuf_we;
    logic [7:0]       cbuf_waddr;
    logic [DW-1:0]    cbuf_wdata;
    logic [31:0]      cbuf_rdata;
    logic [31:0]      cbuf_rdata_q;
    logic [31:0]      cbuf_q;   // V4.2: cbuf_rdata registered in R_RD
    wire [31:0] vpost_word = vpost_lane(cbuf_rdata, vp_op, vp_scalar, vp_shift);


    // C 缂撳啿锛歞rain-major锛?6 涓嫭绔嬬殑 512 x 32 RAM锛堟瘡鎷嶅悇鍐欎竴涓瓧锛夈€?
    // 涓嶈兘鍐欐垚 512x512 鐨勫 RAM锛歏ivado 浼氭妸瀹冨睍鎴?98k 涓Е鍙戝櫒
    // 锛?026-12-10 瀹炴祴 LUT 159K / FF 222K锛夛紝蹇呴』涓€涓?bank 涓€涓暟缁勩€?
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b0  [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b1  [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b2  [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b3  [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b4  [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b5  [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b6  [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b7  [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b8  [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b9  [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b10 [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b11 [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b12 [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b13 [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b14 [0:CWD-1];
    (* ram_style = "block" *) logic [ACC_W-1:0] cbuf_b15 [0:CWD-1];

    // r_c_off锛堣涓诲簭 m*48+n锛?> {c_idx[7:0], c_bank[3:0]} 鐨勬槧灏勮〃銆?
    // 鐩存帴鍦?RTL 閲屽仛 /48銆?48 浼氱敓鎴?10 绾х粍鍚堥€昏緫锛?50 MHz 涓嬫渶宸?
    // WNS -0.981 ns锛?026-12-11 瀹炵幇瀹炴祴锛屽叧閿矾寰?r_c_off -> cbuf ADDR锛夈€?
    // 杩欓噷鏀规垚 3072x12 鐨?ROM锛屽唴瀹瑰湪 elaboration 鏃剁畻濂斤紱out-of-context
    // 鏈€灏忎緥瀹炴祴鎺ㄦ柇涓?1 x RAMB36E1銆? RAMD锛岄櫎娉曚笉鍐嶈繘纭欢銆?
    (* rom_style = "block" *) logic [11:0] c_map_rom [0:CWRD-1];

    function automatic logic [11:0] c_map_f (input int i);
        int m, n, gc, j, serk;
        m    = i / 48;                                  // 閫昏緫琛?0..63
        n    = i % 48;                                  // 杈撳嚭鍒?0..47
        gc   = n / 16;                                  // tile 鍒?0..2
        j    = n % 16;                                  // tile 鍐呭垪 0..15
        serk = (m / 32) * 96 + gc * 32 + (m % 32);      // drain-major 缁勫唴鍋忕Щ
        c_map_f = { 8'(j * 12 + serk / 16), 4'(serk % 16) };
    endfunction

    initial begin
        for (int i = 0; i < CWRD; i++)
            c_map_rom[i] = c_map_f(i);
    end

    logic [CRW-1:0] c_off_rd;      // 璇昏姹傞攣瀛樼殑 C 涓嬫爣
    logic [11:0]    c_map_q;       // ROM 瀵勫瓨杈撳嚭锛歿c_idx[7:0], c_bank[3:0]}
    // DMA 鐨?C 璇诲彛鐩存帴鎺?ROM 杈撳叆锛堜笉鍐嶈繃涓€绾?c_off_rd 瀵勫瓨鍣級锛?
    // 杩欐牱 c_raddr(T) -> cbuf_rdata(T+2)锛屼笌 npu_dma 鐨?2 绾?valid 娴佹按瀵归綈銆?
    wire [CRW-1:0]  c_map_in = c_off_rd;
    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) c_map_q <= '0;
        else                c_map_q <= c_map_rom[c_map_in];
    end

    wire [7:0]        c_idx  = c_map_q[11:4];
    // V3: DMA reads the 16 banks in drain order (512bit); host still uses c_map.
    wire [7:0]        c_rd_idx = dma_c_sel ? dma_c_idx : c_idx;       // drain-major 缁勫彿 0..191
    logic [3:0]       c_bank_d;
    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) c_bank_d <= '0;
        else                c_bank_d <= c_map_q[3:0];
    end
    wire [3:0]        c_bank = c_bank_d;        // lane 鍙?
    assign cfg_start = (run_state == S_START);
    assign o_rd_en   = o_rd_en_r;

    always_ff @(posedge s_axi_aclk) begin
        if (!core_rst_n) begin
            run_state     <= S_IDLE;
            start_rst_reg <= 1'b0;
            rst_cnt       <= '0;
            settle_cnt    <= '0;
            drain_j       <= '0;
            ser_g         <= '0;
            cbuf_we       <= 1'b0;
            cbuf_waddr    <= '0;
            cbuf_wdata    <= '0;
            cap           <= '0;
            o_rd_en_r     <= 1'b0;
            cap_en_r      <= 1'b0;
            q_wait        <= '0;
            run_cyc       <= '0;
        end else begin
            cbuf_we  <= 1'b0;
            o_rd_en_r <= 1'b0;
            cap_en_r  <= 1'b0;
            unique case (run_state)
                S_IDLE: begin
                    start_rst_reg <= 1'b0;
                    if (start_all) begin
                        run_state     <= S_RST;
                        start_rst_reg <= 1'b1;              // 闃靛垪鍏堝浣?
                        rst_cnt       <= '0;
                        drain_j       <= '0;
                        ser_g         <= '0;
                    end
                end

                S_RST: begin
                    // 闃靛垪澶嶄綅淇濇寔 4 鎷嶏細椤轰究鎶?drain 璁℃暟鍣?dcnt 娓呭共鍑€銆?
                    // 澶嶄綅閲婃斁鍚庤繕瑕佽繘 S_RWAIT锛歱e_tile 鍐呴儴鏈?tile->row->PE
                    // 涓夌骇澶嶄綅瀵勫瓨锛屽鍔?PE 鏈湴涓€绾э紱绛夊浣嶆爲鍏ㄩ儴閲婃斁鍚庢墠
                    // 鍏佽 feeder 璧峰杺锛屽惁鍒欏墠鍑犱釜 k step 浼氳澶嶄綅鎸℃帀銆?
                    if (rst_cnt == 4'd3) begin
                        start_rst_reg <= 1'b0;
                        rst_cnt       <= '0;
                        run_state     <= S_RWAIT;
                    end else begin
                        rst_cnt <= rst_cnt + 1'b1;
                    end
                end

                S_RWAIT: begin
                    if (rst_cnt == 4'd3) begin
                        rst_cnt   <= '0;
                        run_state <= S_START;
                    end else begin
                        rst_cnt <= rst_cnt + 1'b1;
                    end
                end

                S_START: begin
                    run_state  <= S_FEED;                   // cfg_start 鍦ㄦ湰鎷嶄负楂橈紙缁勫悎锛?
                    settle_cnt <= '0;
                end

                S_FEED: begin
                    if (feed_done) run_state <= S_SETTLE;
                end

                S_SETTLE: begin
                    // 绛夋祦姘达細pe 鏄?3 绾ф祦姘达紝tb_feeder 瀹炴祴瑕?5 鎷嶏紱杩欓噷缁?8 鎷嶏紙涓嶅€奸挶锛?
                    if (settle_cnt == 4'd7) run_state <= S_PULSE;
                    else                    settle_cnt <= settle_cnt + 1'b1;
                end

                S_PULSE: begin
                    // 涓嶅啀鐢ㄧ粍鍚?decode 鐩存帴椹?o_psum 鐨?CE锛涗笅闈?S_PULSE2
                    // 鐨?o_rd_en_r=1 鎵嶆槸闃靛垪鐪熸鐪嬪埌鐨勯偅涓€鎷嶃€?
                    o_rd_en_r <= 1'b1;
                    run_state <= S_PULSE2;
                end

                S_PULSE2: begin
                    // o_rd_en_r=1锛歱e_tile 鍦ㄦ湰鎷嶆妸鏈垪绱姞鍊艰杩?o_psum銆?
                    // cap_en_r 涓嬩竴鎷嶈繘 S_CAPT锛岀粰 cap 涓€涓瘎瀛樺櫒鏉ョ殑 CE銆?
                    cap_en_r  <= 1'b1;
                    run_state <= S_CAPT;
                end

                S_CAPT: begin
                    if (cap_en_r) cap <= o_psum_flat;       // CE 鏉ヨ嚜瀵勫瓨鍣紝涓嶅啀鏉ヨ嚜 run_state
                    ser_g     <= '0;
                    run_state <= S_SER;
                end

                S_SER: begin
                    cbuf_we    <= ~r_q_en;
                    cbuf_waddr <= (drain_j * 8'd12) + {4'b0, ser_g};
                    cbuf_wdata <= cap[ser_g*DW +: DW];
                    if (ser_g == SGRP - 1) begin
                        if (r_q_en) begin
                            q_wait    <= '0;
                            run_state <= S_QFLUSH;
                        end else if (drain_j == TILE[3:0] - 1'b1) begin
                            run_cyc   <= cycle_count;
                            run_state <= S_DONE;
                        end else begin
                            drain_j   <= drain_j + 1'b1;
                            run_state <= S_PULSE;
                        end
                    end else begin
                        ser_g <= ser_g + 1'b1;
                    end
                end

                S_QFLUSH: begin
                    if (q_wait == 4'd9) begin
                        q_wait <= '0;
                        if (drain_j == TILE[3:0] - 1'b1) begin
                            run_cyc   <= cycle_count;
                            run_state <= S_DONE;
                        end else begin
                            drain_j   <= drain_j + 1'b1;
                            run_state <= S_PULSE;
                        end
                    end else begin
                        q_wait <= q_wait + 1'b1;
                    end
                end

                S_DONE: begin
                    if (start_all) begin
                        run_state     <= S_RST;
                        start_rst_reg <= 1'b1;
                        rst_cnt       <= '0;
                        drain_j       <= '0;
                        ser_g         <= '0;
                    end
                end

                default: run_state <= S_IDLE;
            endcase
        end
    end

    // ============================================================ DMA锛圥L DDR3 <-> 鐗囦笂缂撳啿锛?
    npu_dma #(
        .K_MAX   (K_BYTES),
        .NB      (NB),
        .WB      (WB),
        .C_WORDS (CWRD)
    ) u_dma (
        .clk            (s_axi_aclk),
        .rst_n          (core_rst_n),
        .start          (dma_start),
        .a_addr         (dma_a_addr),
        .w_addr         (dma_w_addr),
        .c_addr         (dma_c_addr),
        .k              (r_k),
        .page           (r_page),
        .skip_w         (r_dma_skipw),
        .busy           (dma_busy),
        .done           (dma_done),
        .error          (dma_error),
        .load_active    (dma_load),
        .c_sel          (dma_c_sel),
        .dma_cyc        (dma_cyc_q),
        .calc_cyc       (dma_calc_q),
        .state_dbg      (dma_state),
        .a_we4          (dma_a_we4),
        .a_page         (dma_a_page),
        .a_bank0        (dma_a_bank0),
        .a_woff         (dma_a_woff),
        .a_data         (dma_a_data),
        .w_we4          (dma_w_we4),
        .w_k4           (dma_w_k4),
        .w_off4         (dma_w_off4),
        .w_data4        (dma_w_data4),
        .c_idx          (dma_c_idx),
        .c_drain_data   (dma_c_drain),
        .run_start      (dma_run_start),
        .run_done       (run_state == S_DONE),
        .m_axi_awaddr   (m_axi_awaddr),
        .m_axi_awid     (m_axi_awid),
        .m_axi_awlen    (m_axi_awlen),
        .m_axi_awsize   (m_axi_awsize),
        .m_axi_awburst  (m_axi_awburst),
        .m_axi_awlock   (m_axi_awlock),
        .m_axi_awcache  (m_axi_awcache),
        .m_axi_awprot   (m_axi_awprot),
        .m_axi_awqos    (m_axi_awqos),
        .m_axi_awregion (m_axi_awregion),
        .m_axi_awvalid  (m_axi_awvalid),
        .m_axi_awready  (m_axi_awready),
        .m_axi_wdata    (m_axi_wdata),
        .m_axi_wstrb    (m_axi_wstrb),
        .m_axi_wlast    (m_axi_wlast),
        .m_axi_wvalid   (m_axi_wvalid),
        .m_axi_wready   (m_axi_wready),
        .m_axi_bid      (m_axi_bid),
        .m_axi_bresp    (m_axi_bresp),
        .m_axi_bvalid   (m_axi_bvalid),
        .m_axi_bready   (m_axi_bready),
        .m_axi_araddr   (m_axi_araddr),
        .m_axi_arid     (m_axi_arid),
        .m_axi_arlen    (m_axi_arlen),
        .m_axi_arsize   (m_axi_arsize),
        .m_axi_arburst  (m_axi_arburst),
        .m_axi_arlock   (m_axi_arlock),
        .m_axi_arcache  (m_axi_arcache),
        .m_axi_arprot   (m_axi_arprot),
        .m_axi_arqos    (m_axi_arqos),
        .m_axi_arregion (m_axi_arregion),
        .m_axi_arvalid  (m_axi_arvalid),
        .m_axi_arready  (m_axi_arready),
        .m_axi_rid      (m_axi_rid),
        .m_axi_rdata    (m_axi_rdata),
        .m_axi_rresp    (m_axi_rresp),
        .m_axi_rlast    (m_axi_rlast),
        .m_axi_rvalid   (m_axi_rvalid),
        .m_axi_rready   (m_axi_rready)
    );

    // C 缂撳啿锛氭瘡鎷?16 涓?bank 鍚勫啓涓€涓瓧锛涜鍙ｄ粠 16 涓?bank 閲岄€変竴涓€?
    // V4.3 hardware requant pipeline (16 lanes = 16 consecutive rows, one channel)
    logic q_a_v, q_b_v, q_b2_v, q_c_v, q_d_v, q_e_we;
    logic [31:0] q_a_d [0:15];
    logic [5:0]  q_a_ch;
    logic [7:0]  q_a_addr, q_b_addr, q_p_addr, q_c_addr, q_d_addr, q_e_waddr;
    logic signed [17:0] q_b_mul;
    logic signed [31:0] q_b_add, q_p_add, q_c_add;
    logic signed [31:0] q_b_d [0:15];
    (* keep = "true", dont_touch = "true" *)
    logic signed [17:0] q_p_mul [0:15];
    logic signed [24:0] q_p_d [0:15];
    logic signed [42:0] q_c_p [0:15];
    logic signed [43:0] q_d_s [0:15];
    logic [DW-1:0] q_e_wdata;

    function automatic logic signed [24:0] q_sat25(input logic signed [31:0] v);
        if (v > 32'sd16777215)       q_sat25 = 25'sd16777215;
        else if (v < -32'sd16777216) q_sat25 = -25'sd16777216;
        else                         q_sat25 = v[24:0];
    endfunction
    function automatic logic [31:0] q_clamp(input logic signed [43:0] v, input logic relu);
        logic signed [43:0] sh;
        logic signed [7:0] q8;
        sh = v >>> QSH;
        if (sh > 44'sd127)       q8 = 8'sd127;
        else if (sh < -44'sd128) q8 = -8'sd128;
        else                     q8 = sh[7:0];
        if (relu && (q8 < 0)) q8 = 8'sd0;
        q_clamp = {{24{q8[7]}}, q8};
    endfunction

    wire q_issue = (run_state == S_SER) && r_q_en;
    wire [2:0] q_grp = ser_g[3:1];
    wire [2:0] q_gcd = (q_grp >= 3'd3) ? (q_grp - 3'd3) : q_grp;
    wire [5:0] q_ch  = {q_gcd[1:0], 4'b0000} + {2'b0, drain_j};

    always_ff @(posedge s_axi_aclk) begin
        if (!core_rst_n) begin
            q_a_v <= 1'b0; q_b_v <= 1'b0; q_b2_v <= 1'b0;
            q_c_v <= 1'b0; q_d_v <= 1'b0; q_e_we <= 1'b0;
        end else begin
            q_a_v <= q_issue;
            if (q_issue) begin
                for (int i = 0; i < 16; i++)
                    q_a_d[i] <= cap[ser_g*DW + i*32 +: 32];
                q_a_ch   <= q_ch;
                q_a_addr <= (drain_j * 8'd12) + {4'b0, ser_g};
            end
            q_b_v <= q_a_v;
            if (q_a_v) begin
                for (int i = 0; i < 16; i++) q_b_d[i] <= q_a_d[i];
                q_b_mul  <= q_mul[q_a_ch];
                q_b_add  <= q_add[q_a_ch];
                q_b_addr <= q_a_addr;
            end
            // B2: replicate the table outputs per DSP lane so the BRAM/LUTRAM
            // read output does not drive 16 DSP B ports across the die.
            q_b2_v <= q_b_v;
            if (q_b_v) begin
                for (int i = 0; i < 16; i++) begin
                    q_p_d[i]   <= q_sat25(q_b_d[i]);
                    q_p_mul[i] <= q_b_mul;
                end
                q_p_add  <= q_b_add;
                q_p_addr <= q_b_addr;
            end
            q_c_v <= q_b2_v;
            if (q_b2_v) begin
                for (int i = 0; i < 16; i++)
                    q_c_p[i] <= q_p_d[i] * q_p_mul[i];
                q_c_add  <= q_p_add;
                q_c_addr <= q_p_addr;
            end
            q_d_v <= q_c_v;
            if (q_c_v) begin
                for (int i = 0; i < 16; i++)
                    q_d_s[i] <= {q_c_p[i][42], q_c_p[i]}
                              + {{12{q_c_add[31]}}, q_c_add}
                              + (44'sd1 <<< (QSH-1));
                q_d_addr <= q_c_addr;
            end
            q_e_we <= q_d_v;
            if (q_d_v) begin
                for (int i = 0; i < 16; i++)
                    q_e_wdata[i*32 +: 32] <= q_clamp(q_d_s[i], r_q_relu);
                q_e_waddr <= q_d_addr;
            end
        end
    end

    wire cbuf_wr_en   = r_q_en ? q_e_we    : cbuf_we;
    wire [7:0] cbuf_wr_addr = r_q_en ? q_e_waddr : cbuf_waddr;
    wire [DW-1:0] cbuf_wr_data = r_q_en ? q_e_wdata : cbuf_wdata;

    always_ff @(posedge s_axi_aclk) begin
        if (cbuf_wr_en) begin
            cbuf_b0 [cbuf_wr_addr] <= cbuf_wr_data[ 0*ACC_W +: ACC_W];
            cbuf_b1 [cbuf_wr_addr] <= cbuf_wr_data[ 1*ACC_W +: ACC_W];
            cbuf_b2 [cbuf_wr_addr] <= cbuf_wr_data[ 2*ACC_W +: ACC_W];
            cbuf_b3 [cbuf_wr_addr] <= cbuf_wr_data[ 3*ACC_W +: ACC_W];
            cbuf_b4 [cbuf_wr_addr] <= cbuf_wr_data[ 4*ACC_W +: ACC_W];
            cbuf_b5 [cbuf_wr_addr] <= cbuf_wr_data[ 5*ACC_W +: ACC_W];
            cbuf_b6 [cbuf_wr_addr] <= cbuf_wr_data[ 6*ACC_W +: ACC_W];
            cbuf_b7 [cbuf_wr_addr] <= cbuf_wr_data[ 7*ACC_W +: ACC_W];
            cbuf_b8 [cbuf_wr_addr] <= cbuf_wr_data[ 8*ACC_W +: ACC_W];
            cbuf_b9 [cbuf_wr_addr] <= cbuf_wr_data[ 9*ACC_W +: ACC_W];
            cbuf_b10[cbuf_wr_addr] <= cbuf_wr_data[10*ACC_W +: ACC_W];
            cbuf_b11[cbuf_wr_addr] <= cbuf_wr_data[11*ACC_W +: ACC_W];
            cbuf_b12[cbuf_wr_addr] <= cbuf_wr_data[12*ACC_W +: ACC_W];
            cbuf_b13[cbuf_wr_addr] <= cbuf_wr_data[13*ACC_W +: ACC_W];
            cbuf_b14[cbuf_wr_addr] <= cbuf_wr_data[14*ACC_W +: ACC_W];
            cbuf_b15[cbuf_wr_addr] <= cbuf_wr_data[15*ACC_W +: ACC_W];
        end
    end

    // 璇诲彛锛氭瘡涓?bank 鍚勮嚜瀵勫瓨杈撳嚭锛屽啀鍦ㄥ瘎瀛樺櫒涔嬪悗鍋?16:1 缁勫悎閫夋嫨銆?
    // 涓嶈兘鎶婇€夋嫨鍐欒繘鍚屼竴涓?always_ff锛堝嵆 cbuf_rdata <= cbuf_bX[c_idx]锛夛細
    // Vivado 浼氭妸 16 涓暟缁勫苟鎴愪竴涓€?6 鍐欏彛鈥濈殑 RAM锛屽垽 ram_style=block
    // infeasible 鑰岄€€鍖栨垚 LUTRAM銆?026-12-10 鏈€灏忛獙璇侊細甯?case 鈫?0 RAMB /
    // 5632 RAMD锛涙媶鎴愨€滃悇鑷瘎瀛?+ 缁勫悎 mux鈥濃啋 16 RAMB18 / 0 RAMD銆?
    // 杩欐牱 cqX 浠嶅湪 R_RD 鎷嶆湯鏇存柊锛孯_RV 閲囨牱锛屽欢杩熶笌鍘熸潵涓€鑷达紙1 鎷嶏級銆?
    logic [ACC_W-1:0] cq0, cq1, cq2, cq3, cq4, cq5, cq6, cq7;
    logic [ACC_W-1:0] cq8, cq9, cq10, cq11, cq12, cq13, cq14, cq15;

    always_ff @(posedge s_axi_aclk) begin
        cq0  <= cbuf_b0 [c_rd_idx];
        cq1  <= cbuf_b1 [c_rd_idx];
        cq2  <= cbuf_b2 [c_rd_idx];
        cq3  <= cbuf_b3 [c_rd_idx];
        cq4  <= cbuf_b4 [c_rd_idx];
        cq5  <= cbuf_b5 [c_rd_idx];
        cq6  <= cbuf_b6 [c_rd_idx];
        cq7  <= cbuf_b7 [c_rd_idx];
        cq8  <= cbuf_b8 [c_rd_idx];
        cq9  <= cbuf_b9 [c_rd_idx];
        cq10 <= cbuf_b10[c_rd_idx];
        cq11 <= cbuf_b11[c_rd_idx];
        cq12 <= cbuf_b12[c_rd_idx];
        cq13 <= cbuf_b13[c_rd_idx];
        cq14 <= cbuf_b14[c_rd_idx];
        cq15 <= cbuf_b15[c_rd_idx];
    end

    // V3: 16 banks at the same idx -> 512bit drain-order word for the DMA
    assign dma_c_drain = {cq15, cq14, cq13, cq12, cq11, cq10, cq9, cq8,
                          cq7, cq6, cq5, cq4, cq3, cq2, cq1, cq0};

    // V4.0: host C read is raw int32 (no cpost in the AXI-Lite read path -- it
    // was the -2.0 ns critical path). cpost stays in the DMA drain, where it
    // is pipelined; the PS can do relu/shift/sat in software if needed.

    always_comb begin
        unique case (c_bank)
            4'd0:  cbuf_rdata = cq0;
            4'd1:  cbuf_rdata = cq1;
            4'd2:  cbuf_rdata = cq2;
            4'd3:  cbuf_rdata = cq3;
            4'd4:  cbuf_rdata = cq4;
            4'd5:  cbuf_rdata = cq5;
            4'd6:  cbuf_rdata = cq6;
            4'd7:  cbuf_rdata = cq7;
            4'd8:  cbuf_rdata = cq8;
            4'd9:  cbuf_rdata = cq9;
            4'd10: cbuf_rdata = cq10;
            4'd11: cbuf_rdata = cq11;
            4'd12: cbuf_rdata = cq12;
            4'd13: cbuf_rdata = cq13;
            4'd14: cbuf_rdata = cq14;
            4'd15: cbuf_rdata = cq15;
        endcase
    end

    // ============================================================ AXI4-Lite 璇婚€氶亾
    // S_AR 鏀跺湴鍧€ -> R_MAP 鏌ユ槧灏?ROM锛? 鎷嶏級-> R_RD 浠?C 缂撳啿鍙栨暟 -> R_RV 鍥炴暟鎹?
    // 锛圧OM 鏄瘎瀛樿緭鍑猴紝澶氬嚭鐨?R_MAP 鍙负鍚告敹杩?1 鎷嶅欢杩熴€傦級
    typedef enum logic [2:0] { R_AR, R_MAP, R_RD, R_LATCH, R_RV } rd_state_e;
    rd_state_e         rd_state;
    logic              arready_q, rvalid_q;
    logic [AXI_AW-1:0] araddr_q;
    logic [31:0]       rdata_q, rdata_comb;
    logic              r_hs, is_c_win;

    assign s_axi_arready = arready_q;
    assign s_axi_rvalid  = rvalid_q;
    assign s_axi_rresp   = 2'b00;
    assign s_axi_rdata   = rdata_q;
    assign r_hs          = s_axi_rvalid & s_axi_rready;
    assign is_c_win      = (araddr_q == A_C_DATA) || (araddr_q == A_C_AUTO);

    // V4.3 free-running performance counters (not reset by per-GEMM array reset)
    logic [31:0] perf_cycle, perf_mac_cyc, perf_op_lo, perf_op_hi;
    wire [32:0] perf_op_sum = {1'b0, perf_op_lo} + 33'd3072;
    wire perf_feed = op_valid & ~o_rd_en;
    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            perf_cycle <= '0; perf_mac_cyc <= '0; perf_op_lo <= '0; perf_op_hi <= '0;
        end else begin
            perf_cycle <= perf_cycle + 1'b1;
            if (perf_feed) begin
                perf_mac_cyc <= perf_mac_cyc + 1'b1;
                perf_op_lo   <= perf_op_sum[31:0];
                if (perf_op_sum[32]) perf_op_hi <= perf_op_hi + 1'b1;
            end
        end
    end


    always_comb begin
        unique case (araddr_q)
            A_ID:        rdata_comb = ID_VALUE;
            // [0] busy, [1] done, [15:8] err_flags
            A_STATUS:    rdata_comb = {16'b0, err_flags, 6'b0,
                                       (run_state == S_DONE),
                                       ((run_state != S_IDLE) && (run_state != S_DONE))};
            A_K:         rdata_comb = {16'b0, r_k};
            A_PAGE:      rdata_comb = {31'b0, r_page};
            A_W_BASE:    rdata_comb = {{(32-WCW){1'b0}}, r_w_base};
            A_W_CACHE:   rdata_comb = WSTEP[31:0];
            A_CNT_KSTEP: rdata_comb = cnt_kstep;
            A_CNT_STALL: rdata_comb = cnt_stall;
            A_OP_LO:     rdata_comb = op_count[31:0];
            A_OP_HI:     rdata_comb = op_count[63:32];
            A_MAC_CYC:   rdata_comb = mac_active_cycles;
            A_CYCLE:     rdata_comb = cycle_count;
            A_FSTALL:    rdata_comb = {30'b0, r_force_stall};
            A_DRAIN_J:   rdata_comb = {28'b0, drain_j};
            A_RUN_CYC:   rdata_comb = run_cyc;
            A_QUANT_CTRL:rdata_comb = {30'b0, r_q_relu, r_q_en};
            A_PERF_CYCLE: rdata_comb = perf_cycle;
            A_PERF_MAC:   rdata_comb = perf_mac_cyc;
            A_PERF_OP_LO: rdata_comb = perf_op_lo;
            A_PERF_OP_HI: rdata_comb = perf_op_hi;
            A_DMA_STATUS:rdata_comb = {25'b0, dma_state, dma_error, dma_done, dma_busy};
            A_DMA_A:     rdata_comb = dma_a_addr;
            A_DMA_W:     rdata_comb = dma_w_addr;
            A_DMA_C:     rdata_comb = dma_c_addr;
            A_DMA_CYC:   rdata_comb = dma_cyc_q;
            A_DMA_CALC:  rdata_comb = dma_calc_q;
            A_A_BANK:    rdata_comb = {{(32-ARW){1'b0}}, r_a_bank};
            A_A_WOFF:    rdata_comb = {{(32-AWW){1'b0}}, r_a_woff};
            A_A_PAGE:    rdata_comb = {31'b0, r_a_page};
            A_W_K:       rdata_comb = {{(32-KRW){1'b0}}, r_w_k};
            A_W_OFF:     rdata_comb = {29'b0, r_w_off};
            A_C_OFF:     rdata_comb = {{(32-CRW){1'b0}}, r_c_off};
            A_C_DATA,
            A_C_AUTO:    rdata_comb = cbuf_rdata;   // V4.0: host read is raw int32
            A_CPOST:     rdata_comb = {25'b0, r_cpost_en, r_cpost_relu, r_cpost_shift};
            default:     rdata_comb = v_rd;
        endcase
    end

    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            rd_state  <= R_AR;
            arready_q <= 1'b0;
            rvalid_q  <= 1'b0;
            araddr_q  <= '0;
            rdata_q   <= '0;
            c_off_inc <= 1'b0;
            c_off_rd  <= '0;
            cbuf_rdata_q <= '0;
        end else begin
            c_off_inc <= 1'b0;                       // 榛樿娓咃紙鍙珮 1 鎷嶏級
            unique case (rd_state)
                R_AR: begin
                    if (arready_q && s_axi_arvalid) begin     // 鎻℃墜鎴愮珛
                        arready_q <= 1'b0;
                        araddr_q  <= s_axi_araddr;
                        c_off_rd  <= r_c_off;                // 閿佸瓨鏈璇荤殑 C 涓嬫爣
                        rd_state  <= R_MAP;
                    end else begin
                        arready_q <= 1'b1;
                    end
                end

                R_MAP: begin
                    rd_state <= R_RD;                    // ROM 杈撳嚭鍦ㄦ湰鎷嶆湯瀵勫瓨杩?c_map_q
                end

                R_RD: begin
                    rd_state <= R_LATCH;                    // cq 宸叉寜 c_map_q 瑁呰浇锛宑buf_rdata 鏈夋晥
                end

                R_LATCH: begin
                    cbuf_rdata_q <= cbuf_rdata;
                    rd_state <= R_RV;
                end

                R_RV: begin
                    rvalid_q <= 1'b1;
                    // V4.2 inline VU: when V_OP[4]=1 the C window returns the
                    // post-processed word (same op/scalar/shift registers as the
                    // vector unit).  Zero extra cycles: it sits in the existing
                    // R_RV stage, so no change to the GEMM datapath.
                    // V4.2 inline VU read-time post is disabled: it put a mux +
                    // 33-bit add/shift in the cbuf->rdata_q path (cq14 -> rdata_q
                    // was a top violation).  Raw int32 C is returned; post stays
                    // in the 8-lane vector unit (register mode) for now.
                    rdata_q  <= is_c_win ? cbuf_rdata_q : rdata_comb;
                    if (r_hs) begin                          // 鏁版嵁琚彇璧扮殑閭ｆ媿
                        rvalid_q <= 1'b0;
                        rd_state <= R_AR;
                        // 鑷璇伙細C_OFF 鍓嶈繘涓€鏍硷紙鍙戣剦鍐诧紝鐢卞瘎瀛樺櫒鍧楁墽琛岋級
                        if (is_c_win && (araddr_q == A_C_AUTO)) c_off_inc <= 1'b1;
                    end
                end

                default: rd_state <= R_AR;
            endcase
        end
    end

    // V4.1 向量单元寄存器组（araddr_q 已声明）
    // WITH_VUNIT=1 in V4.1; the 7-stage pipe closes 200 MHz OOC. Set to 0 for the V4.0 baseline.
    generate
        if (WITH_VUNIT) begin : g_vunit
            vunit_regs #(.LANES(8), .W(32)) u_vunit_regs (
                .clk     (s_axi_aclk),
                .rst_n   (core_rst_n),
                .wr_en   (wr_hs),
                .wr_addr (awaddr_q),
                .wr_data (wdata_q),
                .rd_addr (araddr_q),
                .rd_data (vu_rd),
                .busy    (),
                .done    (),
                .o_op      (vp_op),
                .o_shift   (vp_shift),
                .o_scalar  (vp_scalar),
                .o_post_en (vp_en)
            );
        end else begin : g_no_vunit
            assign vu_rd     = 32'hDEAD_BEEF;
            assign vp_op     = 4'd0;
            assign vp_shift  = 5'd0;
            assign vp_scalar = 32'd0;
            assign vp_en     = 1'b0;
        end
    endgenerate

    // 鏈敤杈撳叆锛氬彧涓轰簡璁╃患鍚?浠跨湡涓嶅嚭 "unused" 鍣煶锛坵strb 鎸夋暣瀛楀啓澶勭悊锛?
    logic unused_in;
    assign unused_in = &{1'b0, s_axi_awprot, s_axi_arprot, s_axi_wstrb};


    // V4.3: im2col A streaming read advances once per AXI read transaction
    wire im_ast_stb = (rd_state == R_LATCH) && (araddr_q == 12'h134);
    // default read hole: im2col (0x0C8..0x0FC, 0x130..0x134) first, the rest to vunit
    assign v_rd = (((araddr_q >= 12'h0C8) && (araddr_q <= 12'h0FC)) ||
                  ((araddr_q >= 12'h130) && (araddr_q <= 12'h134))) ? im_rd : vu_rd;

    // ============================================================ V4.2 im2col
    // Generic im2col, host-fed image/ A buffers.  The A output stays inside the
    // module; PS reads it back byte by byte and copies it into the A window,
    // so the GEMM/DMA datapath and its timing are untouched.
    generate
        if (WITH_IM2COL) begin : g_im2col
            im2col_gen #(.IMG_AW(13), .A_AW(15)) u_im2col (
                .clk   (s_axi_aclk),
                .rst_n (core_rst_n),
                .we    (wr_hs),
                .waddr (awaddr_q),
                .wdata (wdata_q),
                .raddr (araddr_q),
                .rd_stb(im_ast_stb),
                .rdata (im_rd),
                .busy  (),
                .done  (),
                .az_we (ic_a_we),
                .az_bank(ic_a_bank),
                .az_woff(ic_a_woff),
                .az_data(ic_a_data)
            );
        end else begin : g_no_im2col
            assign im_rd   = 32'hDEAD_BEEF;
            assign ic_a_we = 1'b0;
            assign ic_a_bank = '0;
            assign ic_a_woff = '0;
            assign ic_a_data = '0;
        end
    endgenerate

    // zero-copy control bit (I_CTRL[1])
    always_ff @(posedge s_axi_aclk) begin
        if (!core_rst_n)                          r_i2c_zc <= 1'b0;
        else if (wr_hs && (awaddr_q == 12'h0FC))  r_i2c_zc <= wdata_q[1];
    end

endmodule
