`timescale 1ns/1ps

module tb_flash_npu;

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

    // AXI4-Lite master signals driven by the testbench.
    logic [7:0]  awaddr = 0, araddr = 0;
    logic [31:0] wdata = 0;
    logic awvalid = 0, wvalid = 0, bready = 0;
    logic arvalid = 0, rready = 0;

    wire awready, wready, bvalid, arready, rvalid;
    wire [1:0]  bresp, rresp;
    wire [31:0] rdata;

    wire sclk, mosi, cs_n, busy;
    logic flash_miso = 0;

    axi_spi_core #(.FIFO_DEPTH(2)) dut (
        .aclk          (clk),
        .aresetn       (rst_n),

        .s_axi_awaddr  (awaddr),
        .s_axi_awprot  (3'b000),
        .s_axi_awvalid (awvalid),
        .s_axi_awready (awready),

        .s_axi_wdata   (wdata),
        .s_axi_wstrb   (4'b0011),
        .s_axi_wvalid  (wvalid),
        .s_axi_wready  (wready),

        .s_axi_bresp   (bresp),
        .s_axi_bvalid  (bvalid),
        .s_axi_bready  (bready),

        .s_axi_araddr  (araddr),
        .s_axi_arprot  (3'b000),
        .s_axi_arvalid (arvalid),
        .s_axi_arready (arready),

        .s_axi_rdata   (rdata),
        .s_axi_rresp   (rresp),
        .s_axi_rvalid  (rvalid),
        .s_axi_rready  (rready),

        .sclk          (sclk),
        .mosi          (mosi),
        .cs_n          (cs_n),
        .miso          (flash_miso),
        .busy          (busy)
    );

    // NPU stream input. In this mode the 64th accepted pixel
    // launches the computation; no external start pulse is needed.
    logic pixel_valid = 0;
    logic signed [7:0] pixel_data = 0;
    wire pixel_ready, npu_busy, npu_done;

    logic signed [7:0]  x_unused [0:63];
    logic signed [7:0]  w [0:63][0:9];
    logic signed [31:0] bias [0:9];
    wire  signed [7:0]  y [0:9];

    int accepted;

    npu_dense_64x10 #(.STREAM_INPUT(1'b1)) npu (
        .clk         (clk),
        .rst_n       (rst_n),
        .start       (1'b0),
        .x           (x_unused),
        .w           (w),
        .bias        (bias),
        .shift       (5'd0),
        .relu_en     (1'b0),
        .pixel_valid (pixel_valid),
        .pixel_data  (pixel_data),
        .pixel_ready (pixel_ready),
        .busy        (npu_busy),
        .done        (npu_done),
        .y           (y)
    );

    always @(posedge clk) begin
        if (!rst_n)
            accepted <= 0;
        else if (pixel_valid && pixel_ready)
            accepted <= accepted + 1;
    end

    // Flash[0x10] = 0, Flash[0x11] = 1, ..., Flash[0x4F] = 63.
    function automatic logic [7:0] flash_byte(input logic [23:0] addr);
        if (addr >= FLASH_BASE && addr < FLASH_BASE + PIXELS)
            return 8'(addr - FLASH_BASE);
        return 8'hFF;
    endfunction

    logic [31:0] header = 0;
    int bit_count = 0;
    int frame_count = 0;
    bit frame_open = 0;

    // Mode 0: Flash samples MOSI on the rising edge.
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

    // Mode 0: after the header, drive the next MISO bit on falling SCLK.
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

    // AXI write: send address, send data, then accept the response.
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

    // AXI read: capture data on the RVALID && RREADY edge.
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
        logic [31:0] status, got;

        // Neuron 0 sums pixels 0..7. Other neurons have zero weights.
        for (int i = 0; i < PIXELS; i++) begin
            x_unused[i] = 0;
            for (int j = 0; j < 10; j++)
                w[i][j] = (j == 0 && i < 8) ? 8'sd1 : 8'sd0;
        end
        for (int j = 0; j < 10; j++)
            bias[j] = 0;

        repeat (4) @(negedge clk);
        rst_n = 1;

        wr(CLKDIV, 32'd5);
        wr(LENGTH, FRAME_BYTES);
        wr(CTRL, 32'd1);  // Enable, CPOL=0, CPHA=0.

        // TX RAM: READ opcode, 24-bit address, then 64 dummy bytes.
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

        wr(DMA_COMMAND, 32'd1);

        status = 0;
        for (int poll = 0; poll < 2000 && status[1] !== 1'b1; poll++)
            rd(DMA_STATUS, status);

        if (status[1:0] !== 2'b10 || busy !== 1'b0 || cs_n !== 1'b1)
            $fatal(1, "DMA incomplete: status=%08h busy=%b cs_n=%b",
                   status, busy, cs_n);

        if (frame_count != 1)
            $fatal(1, "Expected one complete SPI frame, got %0d", frame_count);

        // RX_RAM[0..3]: bytes received while transmitting the header.
        // RX_RAM[4..67]: the 64 image pixels.
        for (int i = 0; i < PIXELS; i++) begin
            wr(MEM_ADDR, HEADER_BYTES + i);
            rd(RX_MEM, got);

            if (got !== 32'(i))
                $fatal(1, "Pixel[%0d] RX_RAM[%0d]: expected=%0d got=%08h",
                       i, HEADER_BYTES + i, i, got);

            // Feed the byte actually returned by AXI into the NPU.
            // rd() returns on negedge. Hold data until one rising-edge handshake.
            pixel_data  = got[7:0];
            pixel_valid = 1;
            do @(posedge clk); while (pixel_ready !== 1'b1);
            @(negedge clk);
            pixel_valid = 0;
        end

        $display("PASS: %0d/%0d pixels, %0d SCLK pulses",
                 PIXELS, PIXELS, FRAME_BITS);

        wait (npu_done === 1'b1);
        @(negedge clk);

        if (accepted != PIXELS)
            $fatal(1, "NPU accepted %0d pixels, expected %0d",
                   accepted, PIXELS);

        for (int j = 0; j < 10; j++) begin
            if (y[j] !== ((j == 0) ? 8'sd28 : 8'sd0))
                $fatal(1, "NPU y[%0d]=%0d, expected %0d",
                       j, y[j], (j == 0) ? 28 : 0);
        end

        $display("PASS Flash -> DMA -> AXI -> NPU: 64 handshakes, y[0]=28, y[1..9]=0");
        $finish;
    end

    initial begin
        #1_000_000;
        $fatal(1, "Global timeout");
    end

endmodule