import importlib.util
import io
from pathlib import Path
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("calls", Path(__file__).with_name("check-async-calls.py"))
calls = importlib.util.module_from_spec(spec)
spec.loader.exec_module(calls)

X64 = "engine.exe:\tfile format coff-x86-64\n"
FRAME = """\
1000 <$s4Test9nameTasksyyYaKFTY0_>:
1000: subq $0x10, %rsp
1004: pushq %rbp
1005: pushq %r15
1007: pushq %r12
1009: pushq %rsi
100a: pushq %rdi
100b: pushq %rbx
100c: subq $0x1c8, %rsp    # imm = 0x1C8
1013: leaq 0x80(%rsp), %rbp
101b: movq {source}(%rbp), %rcx
1022: movq %rcx, {destination}(%rbp)
1029: jne 0x1040
102b: leaq 0x148(%rbp), %rsp
1032: popq %rbx
1033: popq %rdi
1034: popq %rsi
1035: popq %r12
1037: popq %r15
1039: popq %rbp
103a: jmp 0x2000 <$s4Test7runningyyYaF>
1040: ud2
"""


class AsyncCallTests(unittest.TestCase):
    def check(self, text):
        return calls.check(io.StringIO(X64 + text))

    def run_tool(self, text, status=0):
        with patch.object(calls.subprocess, "Popen") as popen, patch("sys.stdout", new_callable=io.StringIO) as out, \
                patch("sys.stderr", new_callable=io.StringIO):
            process = popen.return_value.__enter__.return_value
            process.stdout = io.StringIO(text)
            process.wait.return_value = process.returncode = status
            result = calls.main(["engine.exe", "--objdump", "fixture-objdump"])
            return result, out.getvalue()

    def test_rsp_copy_down_before_indirect_jump(self):
        self.assertEqual(self.check("""\
1000 <$s4Test3runyyYaF>:
1000: subq $0x10, %rsp
1004: pushq %rsi
1005: movq 0x18(%rsp), %rax
100a: movq %rax, 0x8(%rsp)
100f: popq %rsi
1010: jmpq *%rcx
"""), (1, 1, 0, []))

    def test_rbp_copy_down(self):
        self.assertEqual(self.check(FRAME.format(source="0x188", destination="0x178")), (1, 1, 0, []))

    def test_swift_642_moves_both_slots_too_high(self):
        result, output = self.run_tool(X64 + FRAME.format(source="0x198", destination="0x188"))
        self.assertEqual(result, 1)
        self.assertIn("0x103a $s4Test9nameTasksyyYaKFTY0_ -> $s4Test7runningyyYaF", output)
        self.assertIn("E-0x10", output)
        self.assertIn("fewer than five", output)

    def test_right_destination_alone_is_insufficient(self):
        result, output = self.run_tool(X64 + FRAME.format(source="0x198", destination="0x178"))
        self.assertEqual(result, 1)
        self.assertIn("1 wrong", output)

    def test_copy_up_across_pop_and_add(self):
        self.assertEqual(self.check("""\
1000 <$s4Test3runyyTQ12_>:
1000: pushq %rax
1001: movq 0x8(%rsp), %rax
1006: movq %rax, 0x28(%rsp)
100b: popq %rax
100c: addq $0x20, %rsp
1010: jmpq *0x100(%rip)   # 0x1116 <__imp_swift_task_switch>
"""), (1, 1, 0, []))

    def test_ignore_ordinary_functions_local_branches_and_switches(self):
        self.assertEqual(self.check("""\
1000 <$s4Test6ChangeOWOe>:
1000: subq $0xb8, %rsp
1007: movq 0xc0(%rsp), %rcx
100f: movq %rcx, 0x8(%rsp)
1014: jmpq *%rax
2000 <$s4Test3runyyYaFTY2_>:
2000: subq $0x38, %rsp
2004: jmp 0x2006
2006: movslq (%rcx,%rax,4), %rax
200a: addq %rcx, %rax
200d: jmpq *%rax
"""), (1, 0, 0, []))

    def test_unknown_stack_adjustment_and_clobbered_load_are_counted(self):
        result, output = self.run_tool(X64 + """\
1000 <$s4Test3runyyYaF>:
1000: subq %rax, %rsp
1003: jmp 0x3000
2000 <$s4Test3runyyYaFTY0_>:
2000: subq $0x10, %rsp
2004: movq 0x10(%rsp), %rcx
2009: xorl %ecx, %ecx
200b: movq %rcx, (%rsp)
200f: jmp 0x3000
""")
        self.assertEqual(result, 0)
        self.assertIn("2 not checked", output)

    def test_invalid_or_incomplete_disassembly_fails_closed(self):
        valid = X64 + "1000 <$s4Test3runyyYaF>:\n1000: retq\n"
        for text, status in (("", 0), (X64 + "1000 <main>:\n1000: retq\n", 0),
                             (valid.replace("x86-64", "arm64"), 0), (valid, 1)):
            with self.subTest(text=text, status=status):
                self.assertEqual(self.run_tool(text, status)[0], 2)


if __name__ == "__main__":
    unittest.main()
