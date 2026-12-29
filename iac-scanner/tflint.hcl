# Config do TFLint usada quando o projeto não tem um .tflint.hcl e TFLINT_CONFIG não foi
# definida. O plugin terraform vem embutido no TFLint, e os outros já estão na imagem, em
# TFLINT_PLUGIN_DIR; sem `version` e `source`, o TFLint usa essas cópias e não acessa a rede.

plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

plugin "aws" {
  enabled = true
}

plugin "azurerm" {
  enabled = true
}

plugin "google" {
  enabled = true
}
