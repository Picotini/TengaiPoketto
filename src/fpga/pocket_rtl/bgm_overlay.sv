// bgm_overlay: "Display BGM Title" -- shows the name of the music that the 68020
// just asked the Z80 to play, as an animated 8x8-font overlay.
//
//   [note] Rising Sun              <- icon, space, title (one line)
//   [note] Player Select /         <- long titles use two lines (split with \n
//          Name Entry 1               in tools/bgm/bgm_titles.json)
//
// Look: no background; glyphs filled with a vertical gradient (white on the
// top row of each text line down to mid-grey on its bottom row) and a 1 px
// black outline (8-neighbourhood).
//
// The block sits at the bottom-left of the UPRIGHT game picture: the outline's
// outer edge is MARGIN px from the left and bottom edges. It slides in from
// the left (fast, then easing out), rests for HOLD_FRAMES frames (4 s), then
// leaves quickly to the right. A new music command restarts it; the same
// command while it is on screen only re-arms the rest timer.
//
// ---- Orientation -------------------------------------------------------
// The core always outputs the raw 320x224 frame (x = hcnt, y = vcnt). For the
// vertical (TATE) games that raw frame holds the picture turned a quarter
// turn (MAME ROT270 data: the game's top edge is at raw x = 319, its left
// edge at raw y = 0). The Pocket scaler undoes that rotation (psikyo_pocket_top
// scaler slots), so the overlay is drawn in the UPRIGHT game frame (u =
// left->right, v = top->bottom, 224 x 320) and mapped back to raw coordinates
// here. It reads upright in every display mode.
//   VERT_ORIENT = 0 : u = y,       v = 319 - x
//   VERT_ORIENT = 1 : u = 223 - y, v = x            (same, turned 180 degrees)
// Horizontal games (vertical = 0): u = x, v = y (320 x 224).
//
// ---- Timing / outline --------------------------------------------------
// The pixel clock enable ce_pix comes every 12 clk and x/y only change on it.
// For the 3x3 outline test, 3 glyph lookups per pixel (rows y-1, y, y+1 of the
// column x+2) are issued on 3 consecutive clk right after ce_pix and travel
// through a 7-stage pipeline; the resulting 3-bit column is shifted into a 3
// column window at the next ce_pix. During pixel m the window therefore holds
// the columns m+1, m, m-1, and the outputs describe pixel m itself:
//   ovl_fill : glyph pixel (draw ovl_gray as grey)
//   ovl_edge : outline pixel (draw black)
`default_nettype none

module bgm_overlay #(
	parameter integer VERT_ORIENT = 0,
	parameter integer HOLD_FRAMES = 240,   // 4 s at 59.92 Hz
	parameter integer MARGIN      = 2,     // px between the outline and the left / bottom edges
	parameter integer SHIFT_IN    = 2      // slide-in easing: step = distance >> SHIFT_IN (>= 1 px)
) (
	input  wire        clk,
	input  wire        ce_pix,
	input  wire        reset,
	input  wire        pause,       // freezes the animation
	input  wire        enable,      // "Display BGM Title" menu option
	input  wire [2:0]  game,        // 0 = no title table for this game
	input  wire        vertical,    // 1 = TATE game (raw frame turned a quarter)

	// sound latch write (psikyo_top), one pulse per command written by the 68020
	input  wire        cmd_wr,
	input  wire [7:0]  cmd,

	// raw video position, changes on ce_pix only
	input  wire [8:0]  x,           // hcnt, 0..319 visible
	input  wire [8:0]  y,           // vcnt, 0..223 visible
	input  wire        vblank,      // frame tick: rising edge

	output reg         ovl_fill = 1'b0,
	output reg         ovl_edge = 1'b0,
	output reg  [7:0]  ovl_gray = 8'd255
);

	localparam integer CELL0 = MARGIN + 1;   // left edge of the first cell (outline sits MARGIN px from the edge)

	// ------------------------------------------------------------------
	// Titles ROM
	// ------------------------------------------------------------------
	reg  [7:0]  cmd_q = 8'd0;
	wire [6:0]  trk_w;
	reg  [6:0]  cur_trk = 7'd0;
	wire [5:0]  w_chars;
	wire        w_two;
	wire [6:0]  t_char;
	wire [7:0]  f_bits;

	reg  [4:0]  t_ch_r  = 5'd0;
	reg         t_line_r = 1'b0;
	reg  [6:0]  f_code_r = 7'd0;
	reg  [2:0]  f_row_r  = 3'd0;

	bgm_data u_data (
		.clk(clk),
		.game(game), .cmd(cmd_q), .trk(trk_w),
		.t_trk(cur_trk), .t_line(t_line_r), .t_ch(t_ch_r), .t_char(t_char),
		.w_trk(cur_trk), .w_chars(w_chars), .w_two(w_two),
		.f_code(f_code_r), .f_row(f_row_r), .f_bits(f_bits)
	);

	// ------------------------------------------------------------------
	// Command event: the latch write has finished (falling edge), cmd_q holds
	// the last byte presented while cmd_wr was high.
	// ------------------------------------------------------------------
	reg cmd_wr_d = 1'b0, ev_d = 1'b0;
	wire ev = cmd_wr_d & ~cmd_wr;

	// ------------------------------------------------------------------
	// Animation FSM, advanced once per frame (vblank rising edge)
	// ------------------------------------------------------------------
	localparam [1:0] S_IDLE = 2'd0, S_IN = 2'd1, S_HOLD = 2'd2, S_OUT = 2'd3;

	wire [8:0] W_u = vertical ? 9'd224 : 9'd320;   // upright frame size
	wire [8:0] H_u = vertical ? 9'd320 : 9'd224;

	reg  [1:0]          st = S_IDLE;
	reg  signed [11:0]  ofs = 12'sd0;      // upright u of the first cell's left edge
	reg  [8:0]          hold_cnt = 9'd0;
	reg  [7:0]          vel = 8'd0;
	reg  [1:0]          start_sr = 2'b00;
	reg                 vblank_d = 1'b0;

	wire signed [11:0] target = CELL0;
	wire signed [11:0] dst_w  = target - ofs;
	wire signed [11:0] stp_r  = dst_w >>> SHIFT_IN;
	wire signed [11:0] stp_w  = (stp_r < 12'sd1) ? 12'sd1 : stp_r;
	wire signed [11:0] w_px   = {3'b000, w_chars, 3'b000};
	wire signed [11:0] ofs_out = ofs + $signed({4'b0000, vel});

	wire ftick = vblank & ~vblank_d & ~pause;

	always @(posedge clk) begin
		vblank_d <= vblank;
		cmd_wr_d <= cmd_wr;
		ev_d     <= ev;
		if (cmd_wr) cmd_q <= cmd;
		start_sr <= {start_sr[0], 1'b0};

		if (reset || !enable) begin
			st       <= S_IDLE;
			start_sr <= 2'b00;
		end else begin
			// ev_d: trk_w (registered ROM lookup of cmd_q) is valid now
			if (ev_d && trk_w != 7'd0) begin
				if (st != S_IDLE && cur_trk == trk_w) begin
					// same music again: keep the block, re-arm the rest timer
					if (st == S_HOLD) hold_cnt <= 9'd0;
					else if (st == S_OUT) st <= S_IN;
				end else begin
					cur_trk  <= trk_w;
					st       <= S_IDLE;          // hidden until the width is known
					start_sr <= 2'b01;
				end
			end

			// two clk later w_chars / w_two (registered ROM output) match cur_trk
			if (start_sr[1]) begin
				ofs <= -w_px - 12'sd1;            // fully off-screen on the left, outline included
				st  <= S_IN;
			end

			if (ftick) begin
				case (st)
					S_IN: begin
						if (dst_w <= stp_w) begin
							ofs      <= target;
							hold_cnt <= 9'd0;
							st       <= S_HOLD;
						end else
							ofs <= ofs + stp_w;
					end
					S_HOLD: begin
						if (hold_cnt >= HOLD_FRAMES - 1) begin
							vel <= 8'd2;
							st  <= S_OUT;
						end else
							hold_cnt <= hold_cnt + 9'd1;
					end
					S_OUT: begin
						ofs <= ofs_out;
						vel <= vel + 8'd3;
						if (ofs_out > $signed({3'b000, W_u})) st <= S_IDLE;
					end
					default: ;
				endcase
			end
		end
	end

	// ------------------------------------------------------------------
	// Glyph pipeline: 3 lookups per pixel period, one per clk
	// ------------------------------------------------------------------
	reg [3:0] ph = 4'd15;             // clk since the last ce_pix
	always @(posedge clk) ph <= ce_pix ? 4'd0 : (ph == 4'd15 ? 4'd15 : ph + 4'd1);

	wire        issue = (ph < 4'd3);
	wire [1:0]  tag_i = ph[1:0];                        // 0: row y-1, 1: row y, 2: row y+1
	wire signed [10:0] xs = $signed({2'b00, x}) + 11'sd2;   // the window centre lags 2 columns
	wire signed [10:0] ys = $signed({2'b00, y}) + ((ph == 4'd0) ? -11'sd1 : (ph == 4'd1) ? 11'sd0 : 11'sd1);
	wire        raw_ok = (xs >= 11'sd0) && (xs < 11'sd320) && (ys >= 11'sd0) && (ys < 11'sd224);

	// A: raw -> upright
	reg [8:0] u_a = 9'd0, v_a = 9'd0;
	reg       ok_a = 1'b0;
	reg [1:0] tag_a = 2'd3;
	always @(posedge clk) begin
		ok_a  <= raw_ok & issue;
		tag_a <= issue ? tag_i : 2'd3;
		if (vertical) begin
			if (VERT_ORIENT == 0) begin
				u_a <= ys[8:0];
				v_a <= 9'd319 - xs[8:0];
			end else begin
				u_a <= 9'd223 - ys[8:0];
				v_a <= xs[8:0];
			end
		end else begin
			u_a <= xs[8:0];
			v_a <= ys[8:0];
		end
	end

	// B: position relative to the block (du >= 0 right of its first cell's left
	//    edge, dv >= 0 below its top row). The block is 8 (or 16) px high and
	//    its last cell row is MARGIN + 1 px above the bottom edge.
	localparam [8:0] MARGIN_P1 = MARGIN + 1;
	wire [8:0] row0 = H_u - MARGIN_P1 - (w_two ? 9'd16 : 9'd8);
	reg signed [11:0] du_b = 12'sd0, dv_b = 12'sd0;
	reg       ok_b = 1'b0;
	reg [1:0] tag_b = 2'd3;
	always @(posedge clk) begin
		du_b  <= $signed({3'b000, u_a}) - ofs;
		dv_b  <= $signed({3'b000, v_a}) - $signed({3'b000, row0});
		ok_b  <= ok_a;
		tag_b <= tag_a;
	end

	// C: cell decomposition. Cell column 0 = icon (line 0), 1 = space,
	//    2.. = text; line 0 / 1 = title text lines
	wire       in_v = (dv_b >= 12'sd0) && (dv_b < (w_two ? 12'sd16 : 12'sd8));
	wire       in_u = (du_b >= 12'sd0) && (du_b < w_px);
	wire       shown = (st != S_IDLE);
	reg        box_c = 1'b0, line_c = 1'b0;
	reg [2:0]  pc_c = 3'd0, gr_c = 3'd0;
	reg [6:0]  cc_c = 7'd0;
	reg [1:0]  tag_c = 2'd3;
	always @(posedge clk) begin
		box_c  <= shown & ok_b & in_u & in_v;
		line_c <= dv_b[3];
		gr_c   <= dv_b[2:0];
		pc_c   <= du_b[2:0];
		cc_c   <= du_b[9:3];
		tag_c  <= tag_b;
		// text ROM address (registered inside bgm_data)
		t_line_r <= dv_b[3];
		t_ch_r   <= du_b[7:3] - 5'd2;
	end

	// D: character code (text ROM data now valid)
	reg        box_d = 1'b0, line_d = 1'b0;
	reg [2:0]  pc_d = 3'd0, gr_d = 3'd0;
	reg [6:0]  cc_d = 7'd0;
	reg [1:0]  tag_d = 2'd3;
	always @(posedge clk) begin
		box_d  <= box_c;
		line_d <= line_c;
		gr_d   <= gr_c;
		pc_d   <= pc_c;
		cc_d   <= cc_c;
		tag_d  <= tag_c;
	end
	reg [6:0] code_d;
	always @(*) begin
		if (cc_d == 7'd0 && !line_d) code_d = 7'h7F;   // note icon
		else if (cc_d < 7'd2)        code_d = 7'h20;
		else                         code_d = t_char;
	end

	// E: font ROM address (registered inside bgm_data)
	reg       box_e = 1'b0;
	reg [2:0] pc_e = 3'd0, gr_e = 3'd0;
	reg [1:0] tag_e = 2'd3;
	always @(posedge clk) begin
		f_code_r <= code_d;
		f_row_r  <= gr_d;
		box_e    <= box_d;
		pc_e     <= pc_d;
		gr_e     <= gr_d;
		tag_e    <= tag_d;
	end

	// F: font data valid
	reg       box_f = 1'b0;
	reg [2:0] pc_f = 3'd0, gr_f = 3'd0;
	reg [1:0] tag_f = 2'd3;
	always @(posedge clk) begin
		box_f <= box_e;
		pc_f  <= pc_e;
		gr_f  <= gr_e;
		tag_f <= tag_e;
	end

	// G: collect the three rows of the column
	reg [2:0] col    = 3'b000;
	reg [2:0] col_gr = 3'd0;
	always @(posedge clk) begin
		if (tag_f != 2'd3) col[tag_f] <= box_f & f_bits[pc_f];
		if (tag_f == 2'd1) col_gr     <= gr_f;
	end

	// window of the last three columns, shifted at ce_pix
	reg [2:0] w0 = 3'b000, w1 = 3'b000, w2 = 3'b000;
	reg [2:0] g0 = 3'd0, g1 = 3'd0;
	always @(posedge clk) if (ce_pix) begin
		w2 <= w1;  w1 <= w0;  w0 <= col;
		g1 <= g0;  g0 <= col_gr;
	end

	// grey of the glyph pixel: row 0 of a text line white ... row 7 mid grey
	function [7:0] grey(input [2:0] r);
		case (r)
			3'd0: grey = 8'd255;
			3'd1: grey = 8'd238;
			3'd2: grey = 8'd221;
			3'd3: grey = 8'd204;
			3'd4: grey = 8'd187;
			3'd5: grey = 8'd170;
			3'd6: grey = 8'd153;
			default: grey = 8'd136;
		endcase
	endfunction

	always @(posedge clk) begin
		ovl_fill <= w1[1];
		ovl_edge <= (|w0 | |w1 | |w2) & ~w1[1];
		ovl_gray <= grey(g1);
	end

endmodule
`default_nettype wire
