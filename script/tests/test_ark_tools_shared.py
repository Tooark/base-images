"""Confere as cópias entre security-scanner e iac-scanner, sem rede: python3 -m unittest discover -s script/tests

Cada imagem é montada só com a própria pasta, então o código comum do ark-tools.sh e o schema do envelope existem
nas duas. Uma correção feita em uma cópia precisa ir para a outra; este teste acusa quando isso não acontece.
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
SOURCE = ROOT / "security-scanner"
COPY = ROOT / "iac-scanner"

# Funções com o mesmo nome nas duas imagens, mas com outro conteúdo de propósito.
DIFFERENT = {
    "cleanup_tmp_dir",
    "_tool_version",
    "usage",
    "do_version",
    "do_full_scan",
    "do_config_scan",
}
FUNCTION_RE = re.compile(r"^([a-z_][a-z0-9_]*)\(\) \{(?:[^\n]*\}$|.*?^\}$)", re.M | re.S)


def functions(image):
  text = (image / "ark-tools.sh").read_text(encoding="utf-8")
  return {match[1]: match[0] for match in FUNCTION_RE.finditer(text)}


class SharedCodeTest(unittest.TestCase):
  def test_functions_with_the_same_name_are_equal(self):
    source, copy = functions(SOURCE), functions(COPY)
    shared = source.keys() & copy.keys() - DIFFERENT

    # Protege o próprio teste: se a expressão parar de achar as funções, nada seria comparado.
    self.assertGreater(len(shared), 30)
    self.assertIn("command_exit_code", shared)

    for name in sorted(shared):
      with self.subTest(function=name):
        self.assertEqual(source[name], copy[name])

  def test_exceptions_are_still_needed(self):
    source, copy = functions(SOURCE), functions(COPY)
    for name in sorted(DIFFERENT):
      with self.subTest(function=name):
        self.assertNotEqual(source.get(name), copy.get(name))

  def test_files_are_equal(self):
    for name in ("docker-entrypoint.sh", "schemas/ark-report-tools.schema.v1.4.json"):
      with self.subTest(file=name):
        self.assertEqual((SOURCE / name).read_bytes(), (COPY / name).read_bytes())


if __name__ == "__main__":
  unittest.main()
