`timescale 1ns/1ps
module gpu_scoreboard;
    import gpu_verify_pkg::*;
    gpu_frame_meta_t frames[$];
    string out_dir = ".", ref_dir, scene_id = "smoke_min_frame_v1";
    string git_sha = "0000000000000000000000000000000000000000";
    string error_text;
    localparam string HW_EVENTS_FILE = "hw_events.jsonl";
    int seed, hw_events_fd;
    bit async_clocks, failed;

    function automatic string json_string(input string value);
        string escaped;
        byte character;
        escaped = $sformatf("%c", 8'h22);
        for (int i = 0; i < value.len(); i++) begin
            character = value.getc(i);
            case (character)
                8'h22, 8'h5c: escaped = $sformatf("%s%c%c", escaped, 8'h5c, character);
                default: if (unsigned'(character) < 32)
                    escaped = $sformatf("%s%cu%04x", escaped, 8'h5c, int'(character));
                else escaped = $sformatf("%s%c", escaped, character);
            endcase
        end
        return $sformatf("%s%c", escaped, 8'h22);
    endfunction
    task automatic issue(input string reason);
        failed = 1;
        if (error_text == "") begin
            error_text = reason;
            $display("VERIFY_ERROR %s", reason);
        end
    endtask

    task automatic compare_plane(
        ref gpu_frame_meta_t frame,
        input plane_t plane,
        input string suffix,
        input int width, bytes_per_pixel,
        input pixel_t actual[], expected[],
        output logic [31:0] crc,
        output int difference_count
    );
        string name;
        int dump_file, ref_file, low, high;
        pixel_t wanted, mismatched_expected;
        bit differs;
        name = $sformatf("frame_%0d_%s.bin", frame.id, suffix);
        dump_file = $fopen({out_dir, "/", name}, "wb");
        if (!dump_file) issue({"cannot write ", name});
        ref_file = ref_dir == "" ? 0 : $fopen({ref_dir, "/", name}, "rb");
        if (ref_dir != "" && !ref_file) issue({"cannot open golden ", name});
        crc = '1;
        difference_count = 0;
        for (int i = 0; i < actual.size(); i++) begin
            if (dump_file) begin
                $fwrite(dump_file, "%c", actual[i][7:0]);
                if (bytes_per_pixel == 2) $fwrite(dump_file, "%c", actual[i][15:8]);
            end
            crc = bytes_per_pixel == 2 ? crc_word(crc, actual[i]) : crc_byte(crc, actual[i][7:0]);
            differs = 0;
            mismatched_expected = 0;
            if (ref_file) begin
                low = $fgetc(ref_file);
                high = bytes_per_pixel == 2 ? $fgetc(ref_file) : 0;
                if (low < 0 || high < 0) begin
                    issue({"truncated golden ", name});
                    $fclose(ref_file);
                    ref_file = 0;
                end else begin
                    wanted = {8'(high), 8'(low)};
                    differs = actual[i] !== wanted;
                    mismatched_expected = wanted;
                end
            end
            // 内建场景验证渲染。所有视频帧都验证显存到输出的量化和缩放。
            if (!differs && i < expected.size() && actual[i] !== expected[i]) begin
                differs = 1;
                mismatched_expected = expected[i];
            end
            if (differs) begin
                difference_count++;
                failed = 1;
                if (!frame.first_diff.valid) begin
                    frame.first_diff = '{valid:1, plane:plane, x:i%width, y:i/width,
                                         got:actual[i], expected:mismatched_expected};
                    $display("FIRST_DIFF frame_id=%0d plane=%s x=%0d y=%0d got=0x%04h expected=0x%04h cmd_seq=%0d",
                             frame.id, plane.name(), i%width, i/width, actual[i], mismatched_expected,
                             frame.cmd_seq);
                end
            end
        end
        crc = ~crc;
        if (dump_file) $fclose(dump_file);
        if (ref_file) begin
            if ($fgetc(ref_file) >= 0) issue({"oversized golden ", name});
            $fclose(ref_file);
        end
    endtask

    task automatic record_frame(input gpu_frame_meta_t frame);
        $display("FRAME frame_id=%0d page=%0d cmd_seq=%0d render_cycles=%0d rgb565_crc32=%08h z16_crc32=%08h rgb332_crc32=%08h timing_diff=%0d",
                 frame.id, frame.page, frame.cmd_seq, frame.render_cycles, frame.rgb_crc, frame.z_crc,
                 frame.video_crc, frame.timing_diff);
        if (frame.timing_diff != 0) issue("video timing mismatch");
        frames.push_back(frame);
    endtask

    task automatic open_hw_events;
        hw_events_fd = $fopen({out_dir, "/", HW_EVENTS_FILE}, "w");
        if (!hw_events_fd) issue({"cannot write ", HW_EVENTS_FILE});
    endtask

    task automatic finish_result(input longint unsigned checks, failures, input string protocol_error);
        int fd;
        gpu_frame_meta_t f;
        string clock_mode;
        if (async_clocks) clock_mode = "async";
        else clock_mode = "sync";
        if (hw_events_fd) $fclose(hw_events_fd);
        fd = $fopen({out_dir, "/result.json"}, "w");
        if (!fd) $fatal(1, "cannot open %s/result.json", out_dir);
        $fwrite(fd, "{\n  \"schema_version\": 1,\n  \"scene_id\": %s,\n  \"seed\": %0d,\n",
                     json_string(scene_id), seed);
        $fwrite(fd, "  \"producer\": \"sv\",\n  \"status\": \"%s\",\n  \"git_sha\": %s,\n  \"clock_mode\": \"%s\",\n",
                     failed || failures != 0 ? "FAIL" : "PASS", json_string(git_sha),
                     clock_mode);
        $fwrite(fd, "  \"protocol_checks\": {\"total\": %0d, \"failures\": %0d, \"first_error\": %s},\n",
                     checks, failures, protocol_error == "" ? "null" : json_string(protocol_error));
        $fwrite(fd, "  \"hw_events_file\": \"%s\",\n", HW_EVENTS_FILE);
        if (error_text != "") $fwrite(fd, "  \"error\": %s,\n", json_string(error_text));
        $fwrite(fd, "  \"frames\": [");
        foreach (frames[i]) begin
            f = frames[i];
            $fwrite(fd, "%s\n    {\"frame_id\": %0d, \"page\": %0d, \"render_cycles\": %0d,\n",
                         i ? "," : "", f.id, f.page, f.render_cycles);
            $fwrite(fd, "     \"rgb565_crc32\": \"0x%08h\", \"z16_crc32\": \"0x%08h\", \"rgb332_crc32\": ",
                         f.rgb_crc, f.z_crc);
            if (f.video) $fwrite(fd, "\"0x%08h\"", f.video_crc);
            else $fwrite(fd, "null");
            $fwrite(fd, ",\n     \"rgb565_diff_count\": %0d, \"z16_diff_count\": %0d, \"rgb332_diff_count\": %0d,\n",
                         f.rgb_diff, f.z_diff, f.video_diff);
            $fwrite(fd, "     \"video_timing_diff_count\": %0d, \"first_diff\": ", f.timing_diff);
            if (f.first_diff.valid)
                $fwrite(fd, "{\"frame_id\": %0d, \"plane\": \"%s\", \"x\": %0d, \"y\": %0d, \"got\": \"0x%04h\", \"expected\": \"0x%04h\", \"cmd_seq\": %0d}",
                             f.id, f.first_diff.plane.name(), f.first_diff.x, f.first_diff.y,
                             f.first_diff.got, f.first_diff.expected, f.cmd_seq);
            else $fwrite(fd, "null");
            $fwrite(fd, ",\n     \"artifacts\": {\"rgb565_bin\": \"frame_%0d_rgb565.bin\", \"z16_bin\": \"frame_%0d_z16.bin\"",
                         f.id, f.id);
            if (f.video) $fwrite(fd, ", \"rgb332_bin\": \"frame_%0d_rgb332.bin\"", f.id);
            $fwrite(fd, "}}");
        end
        $fwrite(fd, "\n  ]\n}\n");
        $fclose(fd);
        if (failed || failures != 0) $fatal(1, "FAIL gpu_verify_tb");
        $display("PASS gpu_verify_tb protocol_checks=%0d frames=%0d", checks, frames.size());
        $finish;
    endtask
endmodule
