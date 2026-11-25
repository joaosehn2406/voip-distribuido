# Um repositório por imagem (central e central-sip usam a mesma; auditoria e o consumer também).
# No MiniStack você pode usar imagens locais (docker build -t central:latest ...)
# definindo services.<nome>.image no terraform.tfvars.

resource "aws_ecr_repository" "service" {
  for_each = local.repositories

  name                 = "${var.project}/${each.key}"
  image_tag_mutability = "MUTABLE"
  force_delete         = var.use_ministack

  image_scanning_configuration {
    scan_on_push = true
  }
}
