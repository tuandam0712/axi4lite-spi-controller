`timescale 1ns/1ps
// One start pulse after DMA completion; fixed 8x8 image at RX_RAM[4..67].
// done = last pixel accepted, error = AXI response error (one-cycle pulses).
module rxram_to_npu (
    input logic clk, rst_n, start,
    output logic busy, done, error,
    output logic [7:0] awaddr, araddr,
    output logic [31:0] wdata,
    output logic [3:0] wstrb,
    output logic awvalid, wvalid, bready, arvalid, rready,
    input logic awready, wready, bvalid, arready, rvalid,
    input logic [1:0] bresp, rresp,
    input logic [31:0] rdata,
    output logic [7:0] pixel_data,
    output logic pixel_valid,
    input logic pixel_ready
);
    typedef enum logic [2:0] {IDLE, WRITE_PTR, WAIT_B, READ_BYTE,
                              WAIT_R, SEND_PIXEL} state_t;
    state_t state;
    logic [5:0] index;
    logic aw_sent, w_sent;

    assign awaddr = 8'h20; // MEM_ADDR register
    assign araddr = 8'h28; // RX_MEM register
    assign wdata = 32'd4 + {26'd0,index};
    assign wstrb = 4'b0001;
    assign busy = state != IDLE;
    assign awvalid = state == WRITE_PTR && !aw_sent;
    assign wvalid  = state == WRITE_PTR && !w_sent;
    assign bready  = state == WAIT_B;
    assign arvalid = state == READ_BYTE;
    assign rready  = state == WAIT_R;
    assign pixel_valid = state == SEND_PIXEL;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE; index <= 0; pixel_data <= 0;
            aw_sent <= 0; w_sent <= 0; done <= 0; error <= 0;
        end else begin
            done <= 0; error <= 0;
            case (state)
                IDLE: if (start) begin
                    index <= 0; aw_sent <= 0; w_sent <= 0; state <= WRITE_PTR;
                end
                WRITE_PTR: begin
                    if (awvalid && awready) aw_sent <= 1;
                    if (wvalid && wready) w_sent <= 1;
                    if ((aw_sent || awready) && (w_sent || wready)) state <= WAIT_B;
                end
                WAIT_B: if (bvalid) begin
                    if (bresp == 2'b00) state <= READ_BYTE;
                    else begin error <= 1; state <= IDLE; end
                end
                READ_BYTE: if (arready) state <= WAIT_R;
                WAIT_R: if (rvalid) begin
                    if (rresp == 2'b00) begin
                        pixel_data <= rdata[7:0]; state <= SEND_PIXEL;
                    end else begin error <= 1; state <= IDLE; end
                end
                SEND_PIXEL: if (pixel_ready) begin
                    if (index == 6'd63) begin done <= 1; state <= IDLE; end
                    else begin
                        index <= index + 1'b1; aw_sent <= 0; w_sent <= 0;
                        state <= WRITE_PTR;
                    end
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
