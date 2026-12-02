`timescale 1ns/1ps

module tb_axi_spi_flash;

    localparam logic [7:0] CTRL        = 8'h00;
    localparam logic [7:0] CLKDIV      = 8'h08;
    localparam logic [7:0] LENGTH      = 8'h14;
    localparam logic [7:0] MEM_ADDR    = 8'h20;
    localparam logic [7:0] TX_MEM      = 8'h24;
    localparam logic [7:0] RX_MEM      = 8'h28;
    localparam logic [7:0] DMA_COMMAND = 8'h2C;
    localparam logic [7:0] DMA_STATUS  = 8'h30;

    logic clk = 0;
    always #5 clk = ~clk;

    logic rst_n = 0;
    logic [7:0] awaddr = 0, araddr = 0;
    logic [31:0] wdata = 0;
    logic awvalid = 0, wvalid = 0, bready = 0;
    logic arvalid = 0, rready = 0;

    wire awready, wready, bvalid, arready, rvalid;
    wire [1:0] bresp, rresp;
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

    // Minimal SPI Flash model: mode 0, command 03, 24-bit address.
    logic [31:0] header = 0;
    integer bit_count = 0;
    integer frame_count = 0;
    bit frame_open = 0;
    logic [23:0] expected_addr = 0;

    function automatic logic [7:0] flash_byte(input logic [23:0] addr);
        case (addr)
            24'h000010: flash_byte = 8'hA5;
            24'h000011: flash_byte = 8'h3C;
            24'h000012: flash_byte = 8'h7E;
            default:    flash_byte = 8'hFF;
        endcase
    endfunction

    // Sample MOSI on rising SCLK. Check the whole frame when CS rises.
    always @(posedge sclk or posedge cs_n or negedge rst_n) begin
        if (!rst_n) begin
            header      = 0;
            bit_count   = 0;
            frame_count = 0;
            frame_open  = 0;
        end else if (cs_n) begin
            if (frame_open) begin
                if (bit_count != 48)
                    $fatal(1, "Expected 48 SCLK pulses, got %0d", bit_count);

                if (header !== {8'h03, expected_addr})
                    $fatal(1, "Wrong SPI header: got %08h expected %08h",
                           header, {8'h03, expected_addr});

                frame_count = frame_count + 1;
            end

            header     = 0;
            bit_count  = 0;
            frame_open = 0;
        end else begin
            frame_open = 1;
            if (bit_count < 32)
                header = {header[30:0], mosi};

            bit_count = bit_count + 1;
        end
    end

    // After header bit 32, drive the first reply bit on the falling edge.
    always @(negedge sclk or posedge cs_n or negedge rst_n) begin : flash_tx
        logic [23:0] reply_addr;
        logic [7:0] reply_byte;

        if (!rst_n || cs_n || bit_count < 32 || header[31:24] != 8'h03) begin
            flash_miso <= 1'b0;
        end else begin
            reply_addr = header[23:0] + 24'((bit_count - 32) / 8);
            reply_byte = flash_byte(reply_addr);
            flash_miso <= reply_byte[7 - ((bit_count - 32) % 8)];
        end
    end

    task automatic wr(
        input logic [7:0] addr,
        input logic [31:0] data
    );
        @(negedge clk);
        awaddr  = addr;
        awvalid = 1;
        do begin
            @(posedge clk);
        end while (!awready);

        @(negedge clk);
        awvalid = 0;
        wdata   = data;
        wvalid  = 1;
        do begin
            @(posedge clk);
        end while (!wready);

        @(negedge clk);
        wvalid = 0;
        bready = 1;
        do begin
            @(posedge clk);
        end while (!bvalid);

        if (bresp !== 2'b00)
            $fatal(1, "AXI write addr=%02h data=%08h BRESP=%b",
                   addr, data, bresp);

        @(negedge clk);
        bready = 0;
    endtask

    task automatic rd(
        input logic [7:0] addr,
        output logic [31:0] data
    );
        @(negedge clk);
        araddr  = addr;
        arvalid = 1;
        do begin
            @(posedge clk);
        end while (!arready);

        @(negedge clk);
        arvalid = 0;
        rready  = 1;
        do begin
            @(posedge clk);
        end while (!rvalid);

        if (rresp !== 2'b00)
            $fatal(1, "AXI read addr=%02h RRESP=%b", addr, rresp);

        data = rdata;
        @(negedge clk);
        rready = 0;
    endtask

    task automatic run_flash_read(
        input logic [23:0] flash_addr,
        input logic [7:0] expected_first,
        input logic [7:0] expected_second
    );
        logic [7:0] tx_bytes [0:5];
        logic [31:0] status, first, second;
        integer frames_before;
        integer polls;

        expected_addr = flash_addr;
        frames_before = frame_count;

        tx_bytes[0] = 8'h03;
        tx_bytes[1] = flash_addr[23:16];
        tx_bytes[2] = flash_addr[15:8];
        tx_bytes[3] = flash_addr[7:0];
        tx_bytes[blvbn] = 8'h04;
        tx_bytes[5] = 8'h00;

        for (integer i = 0; i < 6; i++) begin
            wr(MEM_ADDR, 32'(i));
            wr(TX_MEM, {24'b0, tx_bytes[i]});
        end

        wr(DMA_COMMAND, 32'd1);

        status = 0;
        for (polls = 0; polls < 2000 && status[1] !== 1'b1; polls++)
            rd(DMA_STATUS, status);

        if (status[1:0] !== 2'b10 || busy !== 1'b0 || cs_n !== 1'b1)
            $fatal(1, "DMA did not complete correctly: status=%08h", status);

        if (frame_count != frames_before + 1)
            $fatal(1, "Expected one complete SPI frame");

        // The first four received bytes correspond to command/address.
        wr(MEM_ADDR, 32'd4);
        rd(RX_MEM, first);
        wr(MEM_ADDR, 32'd5);
        rd(RX_MEM, second);

        if (first !== {24'b0, expected_first} ||
            second !== {24'b0, expected_second})
            $fatal(1, "Flash addr=%06h: got %02h %02h, expected %02h %02h",
                   flash_addr, first[7:0], second[7:0],
                   expected_first, expected_second);

        $display("PASS Flash READ addr=%06h RX=%02h %02h, 48 SCLK pulses",
                 flash_addr, first[7:0], second[7:0]);
    endtask

    initial begin
        repeat (4) @(negedge clk);
        rst_n = 1;

        wr(CLKDIV, 32'd5);
        wr(LENGTH, 32'd6);
        wr(CTRL,   32'd1); // Enable, CPOL=0, CPHA=0.

        run_flash_read(24'h000010, 8'hA5, 8'h3C);
        run_flash_read(24'h000011, 8'h3C, 8'h7E);

        $display("SPI FLASH DMA TEST PASSED");
        $finish;
    end

    initial begin
        #1_000_000;
        $fatal(1, "Global timeout");
    end

endmodule