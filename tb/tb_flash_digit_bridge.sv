`timescale 1ns/1ps

module tb_flash_digit_bridge;

    localparam logic [7:0]
        CTRL        = 8'h00,
        CLKDIV      = 8'h08,
        LENGTH      = 8'h14,
        MEM_ADDR    = 8'h20,
        TX_MEM      = 8'h24,
        RX_MEM      = 8'h28,
        DMA_COMMAND = 8'h2C,
        DMA_STATUS  = 8'h30;

    localparam logic [23:0] FLASH_BASE = 24'h000010;
    localparam int PIXELS       = 64;
    localparam int HEADER_BYTES = 4;
    localparam int FRAME_BYTES  = HEADER_BYTES + PIXELS;
    localparam int FRAME_BITS   = FRAME_BYTES * 8;

    logic clk = 0;
    always #5 clk = ~clk;

    logic rst_n = 0;

    logic [7:0]  awaddr = 0, araddr = 0;
    logic [31:0] wdata = 0;
    logic awvalid = 0, wvalid = 0, bready = 0;
    logic arvalid = 0, rready = 0;

    wire awready, wready, bvalid, arready, rvalid;
    wire [1:0]  bresp, rresp;
    wire [31:0] rdata;

    wire sclk, mosi, cs_n, busy;
    logic flash_miso = 0;

    logic owner=0, start=0, allow_pixel=0;
    wire bridge_busy, bridge_done, bridge_error;
    wire [7:0] m_awaddr, m_araddr, pixel_data;
    wire [31:0] m_wdata;
    wire [3:0] m_wstrb;
    wire m_awvalid,m_wvalid,m_bready,m_arvalid,m_rready,pixel_valid,npu_ready;
    wire pixel_ready = allow_pixel && npu_ready;
    rxram_to_npu bridge (
        .clk(clk), .rst_n(rst_n), .start(start), .busy(bridge_busy),
        .done(bridge_done), .error(bridge_error),
        .awaddr(m_awaddr),.araddr(m_araddr),.wdata(m_wdata),.wstrb(m_wstrb),
        .awvalid(m_awvalid),.wvalid(m_wvalid),.bready(m_bready),
        .arvalid(m_arvalid),.rready(m_rready),
        .awready(owner && awready),.wready(owner && wready),.bvalid(owner && bvalid),
        .arready(owner && arready),.rvalid(owner && rvalid),
        .bresp(bresp),.rresp(rresp),.rdata(rdata),
        .pixel_valid(pixel_valid),.pixel_data(pixel_data),.pixel_ready(pixel_ready)
    );
    logic [7:0] image[0:63];
    logic signed [7:0] unused_x[0:63], weights[0:63][0:9];
    logic signed [31:0] bias[0:9];
    logic [4:0] shift;
    wire signed [7:0] scores[0:9];
    wire npu_done,pred_valid;
    wire [3:0] digit;
    npu_dense_64x10 #(.STREAM_INPUT(1)) npu (
        .clk(clk),.rst_n(rst_n),.start(1'b0),.x(unused_x),.w(weights),.bias(bias),
        .shift(shift),.relu_en(1'b0),.busy(),.done(npu_done),.y(scores),
        .pixel_valid(allow_pixel && pixel_valid),.pixel_ready(npu_ready),.pixel_data(pixel_data)
    );
    npu_digit_argmax argmax (.clk(clk),.rst_n(rst_n),.scores_valid(npu_done),
        .scores(scores),.pred_digit(digit),.pred_valid(pred_valid));
    int fd,accepted=0,stalls=0,predictions=0;
    bit held=0;
    logic [7:0] held_data;
    function automatic int num();
        int v;
        if ($fscanf(fd,"%d",v)!=1) $fatal(1,"Incomplete fixture");
        return v;
    endfunction
    always @(posedge clk) if (rst_n) begin
        if (pred_valid) predictions++;
        if (bridge_error) $fatal(1,"Bridge AXI error");
        if (held && (pixel_valid !== 1'b1 || pixel_data !== held_data))
            $fatal(1,"Pixel changed while stalled");
        held = pixel_valid && !pixel_ready;
        held_data = pixel_data;
        if (held) stalls++;
        if (pixel_valid && pixel_ready) begin
            if (accepted >= 128)
                $fatal(1, "Extra pixel after two images");

            if (pixel_data !== image[accepted % 64])
                $fatal(1, "Image %0d pixel %0d: got=%0d expected=%0d",
                    accepted / 64, accepted % 64,
                    pixel_data, image[accepted % 64]);

            accepted++;
        end
    end

    axi_spi_core #(.FIFO_DEPTH(2)) dut (
        .aclk          (clk),
        .aresetn       (rst_n),

        .s_axi_awaddr  (owner ? m_awaddr : awaddr),
        .s_axi_awprot  (3'b000),
        .s_axi_awvalid (owner ? m_awvalid : awvalid),
        .s_axi_awready (awready),

        .s_axi_wdata   (owner ? m_wdata : wdata),
        .s_axi_wstrb   (owner ? m_wstrb : 4'b0011),
        .s_axi_wvalid  (owner ? m_wvalid : wvalid),
        .s_axi_wready  (wready),

        .s_axi_bresp   (bresp),
        .s_axi_bvalid  (bvalid),
        .s_axi_bready  (owner ? m_bready : bready),

        .s_axi_araddr  (owner ? m_araddr : araddr),
        .s_axi_arprot  (3'b000),
        .s_axi_arvalid (owner ? m_arvalid : arvalid),
        .s_axi_arready (arready),

        .s_axi_rdata   (rdata),
        .s_axi_rresp   (rresp),
        .s_axi_rvalid  (rvalid),
        .s_axi_rready  (owner ? m_rready : rready),

        .sclk          (sclk),
        .mosi          (mosi),
        .cs_n          (cs_n),
        .miso          (flash_miso),
        .busy          (busy)
    );

    // READ returns the image stored at FLASH_BASE.
    function automatic logic [7:0] flash_byte(input logic [23:0] addr);
        if (addr >= FLASH_BASE && addr < FLASH_BASE + PIXELS)
            return image[addr - FLASH_BASE];
        return 8'hFF;
    endfunction

    logic [31:0] header = 0;
    int bit_count = 0;
    int frame_count = 0;
    bit frame_open = 0;

    // SPI mode 0: sample MOSI on each rising edge.
    always @(posedge sclk or posedge cs_n or negedge rst_n) begin
        if (!rst_n) begin
            header      = 0;
            bit_count   = 0;
            frame_count = 0;
            frame_open  = 0;
        end else if (cs_n) begin
            if (frame_open) begin
                if (bit_count != FRAME_BITS)
                    $fatal(1, "CS released after %0d SCLK pulses; expected %0d",
                           bit_count, FRAME_BITS);

                if (header !== {8'h03, FLASH_BASE})
                    $fatal(1, "Wrong Flash header: got %08h expected %08h",
                           header, {8'h03, FLASH_BASE});

                frame_count++;
            end
            frame_open = 0;
            bit_count  = 0;
            header     = 0;
        end else begin
            frame_open = 1;
            if (bit_count < 32)
                header = {header[30:0], mosi};
            bit_count++;
        end
    end

    // After the 32-bit header, present the next MISO bit on falling SCLK.
    always @(negedge sclk or posedge cs_n or negedge rst_n) begin : flash_tx
        logic [23:0] reply_addr;
        logic [7:0]  reply_byte;

        if (!rst_n || cs_n || bit_count < 32 || header[31:24] != 8'h03) begin
            flash_miso <= 1'b0;
        end else begin
            reply_addr = header[23:0] + 24'((bit_count - 32) / 8);
            reply_byte = flash_byte(reply_addr);
            flash_miso <= reply_byte[7 - ((bit_count - 32) % 8)];
        end
    end

    task automatic wr(input logic [7:0] addr, input logic [31:0] data);
        @(negedge clk);
        awaddr = addr;
        awvalid = 1;
        do @(posedge clk); while (!awready);

        @(negedge clk);
        awvalid = 0;
        wdata = data;
        wvalid = 1;
        do @(posedge clk); while (!wready);

        @(negedge clk);
        wvalid = 0;
        bready = 1;
        do @(posedge clk); while (!bvalid);

        if (bresp !== 2'b00)
            $fatal(1, "AXI write addr=%02h data=%08h BRESP=%b",
                   addr, data, bresp);

        @(negedge clk);
        bready = 0;
    endtask

    task automatic rd(input logic [7:0] addr, output logic [31:0] data);
        @(negedge clk);
        araddr = addr;
        arvalid = 1;
        do @(posedge clk); while (!arready);

        @(negedge clk);
        arvalid = 0;
        rready = 1;
        do @(posedge clk); while (!rvalid);

        if (rresp !== 2'b00)
            $fatal(1, "AXI read addr=%02h RRESP=%b", addr, rresp);

        data = rdata;
        @(negedge clk);
        rready = 0;
    endtask

    initial begin : test
    logic [7:0]  tx_byte;
    logic [31:0] status;
    int label, gold[0:9], pred, samples, sv_shift;
    int stalls_before;
    int first_gold[0:9];
    bit different_scores;
    string path;

    if (!$value$plusargs("DIGITS=%s", path))
        path = "D:/DoAn/DOANTK1/tb/data/dense_digits.txt";

    fd = $fopen(path, "r");
    if (!fd) $fatal(1, "Cannot open %s", path);

    samples  = num();
    sv_shift = num();
    if (samples < 2 || sv_shift < 0 || sv_shift > 31)
        $fatal(1, "Invalid fixture header");

    // Same model for both images: load weights and bias only once.
    shift = 5'(sv_shift);
    for (int i = 0; i < 64; i++) begin
        unused_x[i] = 0;
        for (int j = 0; j < 10; j++)
            weights[i][j] = 8'(num());
    end
    for (int j = 0; j < 10; j++)
        bias[j] = num();

    // Only one reset, before the first image.
    repeat (4) @(negedge clk);
    rst_n = 1;

    wr(CLKDIV, 32'd5);
    wr(LENGTH, FRAME_BYTES);
    wr(CTRL, 32'd1);

    // Both jobs read 64 bytes from the same Flash address,
    // so TX RAM can keep the same command and dummy bytes.
    for (int i = 0; i < FRAME_BYTES; i++) begin
        case (i)
            0:       tx_byte = 8'h03;
            1:       tx_byte = FLASH_BASE[23:16];
            2:       tx_byte = FLASH_BASE[15:8];
            3:       tx_byte = FLASH_BASE[7:0];
            default: tx_byte = 8'h00;
        endcase
        wr(MEM_ADDR, i);
        wr(TX_MEM, {24'b0, tx_byte});
    end

    for (int job = 0; job < 2; job++) begin
        // Read the NEXT sample; the file stays open between jobs.
        label = num();
        for (int i = 0; i < 64; i++)
            image[i] = 8'(num());

        pred = 0;
        different_scores = 0;
        for (int j = 0; j < 10; j++) begin
            gold[j] = num();
            if (gold[j] > gold[pred]) pred = j;

            if (job == 0)
                first_gold[j] = gold[j];
            else if (gold[j] != first_gold[j])
                different_scores = 1;
        end

        // A stale result must be distinguishable from the new one.
        if (job == 1 && !different_scores)
            $fatal(1, "Choose two samples with different reference scores");

        // The TB owns AXI while it starts and polls the DMA.
        allow_pixel = 0;
        stalls_before = stalls;
        wr(DMA_COMMAND, 32'd1);

        status = 0;
        for (int poll = 0; poll < 2000 && status[1] !== 1'b1; poll++)
            rd(DMA_STATUS, status);

        if (status[1:0] !== 2'b10 || busy !== 1'b0 || cs_n !== 1'b1)
            $fatal(1, "Job %0d: DMA incomplete, status=%08h", job, status);

        if (frame_count != job + 1)
            $fatal(1, "Job %0d: expected %0d SPI frames, got %0d",
                   job, job + 1, frame_count);

        // Last AXI read has completed. Hand the bus to the RTL bridge.
        owner = 1;
        start = 1;
        @(negedge clk);
        start = 0;

        // Hold the first pixel for 3 clocks on BOTH jobs.
        wait (pixel_valid === 1'b1);
        repeat (3) @(posedge clk);
        @(negedge clk);
        allow_pixel = 1;

        wait (bridge_done === 1'b1);
        @(negedge clk);
        owner = 0;

        if (accepted != (job + 1) * 64)
            $fatal(1, "Job %0d: total accepted=%0d", job, accepted);

        if (stalls - stalls_before < 3)
            $fatal(1, "Job %0d: stall test was not exercised", job);

        wait (pred_valid === 1'b1);
        @(negedge clk);

        for (int j = 0; j < 10; j++)
            if (int'($signed(scores[j])) !== gold[j])
                $fatal(1, "Job %0d score[%0d]: RTL=%0d Python=%0d",
                       job, j, $signed(scores[j]), gold[j]);

        if (digit !== 4'(pred))
            $fatal(1, "Job %0d: RTL digit=%0d Python=%0d", job, digit, pred);

        $display("PASS job=%0d accepted=%0d/64 scores=10/10 prediction=%0d label=%0d",
                 job, accepted - job * 64, digit, label);

        // Let the monitor count this pred_valid pulse before the next job.
        @(posedge clk);
        @(negedge clk);
        if (pred_valid !== 1'b0 || predictions != job + 1)
            $fatal(1, "Job %0d: invalid prediction pulse, count=%0d",
                   job, predictions);
    end

        $fclose(fd);
        $display("PASS RESTART: 2 images, no reset, %0d pixels, %0d predictions, 20/20 scores",
                accepted, predictions);
        $finish;
    end

    initial begin
        #1_000_000;
        $fatal(1, "Global timeout");
    end

endmodule
