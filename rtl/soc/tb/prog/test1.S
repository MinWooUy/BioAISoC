.globl _start
_start:
	lui x5, 0x20001 # x5 = 0x2000_1000, nơi cắt kết quả
	li x6, 25 # a
	li x7, 17 # b
	add x8, x6, x7 # a + b
	sw x8, 0(x5)
	sub x9, x6, x7 # a - b
	sw x9, 4(x5)
	j . # dừng tại chỗ
	
.data
	.word 0x20001000, 42
	.word 0x20001004, 8
	.word 0
