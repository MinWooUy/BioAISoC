../../cpu/hazard3/example_soc/libfpga/common/onehot_mux.v
../../cpu/hazard3/example_soc/libfpga/busfabric/ahbl_splitter.v
../../cpu/hazard3/example_soc/libfpga/mem/sram_sync.v
../../cpu/hazard3/example_soc/libfpga/mem/ahb_sync_sram.v
../../soc/soc_bus.v
../../soc/soc_top.v

// CPU hazard3
// +incdir+.. : Không phải 1 file. Nó chỉ thư mục để tìm các file .vh, thiếu sẽ báo lỗi

+incdir+../../cpu/hazard3/hdl
../../cpu/hazard3/hdl/arith/hazard3_alu.v
../../cpu/hazard3/hdl/arith/hazard3_branchcmp.v
../../cpu/hazard3/hdl/arith/hazard3_mul_fast.v
../../cpu/hazard3/hdl/arith/hazard3_muldiv_seq.v
../../cpu/hazard3/hdl/arith/hazard3_onehot_encode.v
../../cpu/hazard3/hdl/arith/hazard3_onehot_priority.v
../../cpu/hazard3/hdl/arith/hazard3_onehot_priority_dynamic.v
../../cpu/hazard3/hdl/arith/hazard3_priority_encode.v
../../cpu/hazard3/hdl/arith/hazard3_shift_barrel.v
../../cpu/hazard3/hdl/hazard3_core.v
../../cpu/hazard3/hdl/hazard3_cpu_1port.v
../../cpu/hazard3/hdl/hazard3_csr.v
../../cpu/hazard3/hdl/hazard3_decode.v
../../cpu/hazard3/hdl/hazard3_frontend.v
../../cpu/hazard3/hdl/hazard3_instr_decompress.v
../../cpu/hazard3/hdl/hazard3_irq_ctrl.v
../../cpu/hazard3/hdl/hazard3_pmp.v
../../cpu/hazard3/hdl/hazard3_power_ctrl.v
../../cpu/hazard3/hdl/hazard3_regfile_1w2r.v
../../cpu/hazard3/hdl/hazard3_triggers.v
