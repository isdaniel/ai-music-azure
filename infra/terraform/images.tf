locals {
  app_dir = abspath("${path.module}/../../app") # only used to hash the sources

  # Image tags are CONTENT HASHES of the source files: edit generate_v15.py (or the Dockerfile) and the next `terraform apply`
  # rebuilds the image and rolls the job to the new tag. No manual version bumps, no stale images.
  v15_files   = ["Dockerfile.v15", "generate_v15.py"]
  fetch_files = ["Dockerfile.fetch", "fetch.py"]
  v15_tag     = substr(sha256(join("", [for f in local.v15_files : filesha256("${local.app_dir}/${f}")])), 0, 12)
  fetch_tag   = substr(sha256(join("", [for f in local.fetch_files : filesha256("${local.app_dir}/${f}")])), 0, 12)
  v15_image   = "${var.name_prefix}-v15:${local.v15_tag}"
  fetch_image = "${var.name_prefix}-fetch:${local.fetch_tag}"
}

# Terraform cannot build images itself, so a local step runs `az acr build` (cloud build inside ACR: no local docker needed).
# build_image.py skips images that already exist and retries transient failures (Docker Hub token timeouts are common).
resource "terraform_data" "build_v15" {
  triggers_replace = [local.v15_image, azurerm_container_registry.main.id]

  provisioner "local-exec" {
    # Runs from infra/ with relative paths and NO quotes: Windows passes quotes through literally, relative paths never have spaces.
    working_dir = "${path.module}/.."
    command     = "${var.python_command} build_image.py --registry ${azurerm_container_registry.main.name} --image ${local.v15_image} --dockerfile Dockerfile.v15 --context ../app"
  }
}

resource "terraform_data" "build_fetch" {
  triggers_replace = [local.fetch_image, azurerm_container_registry.main.id]

  provisioner "local-exec" {
    working_dir = "${path.module}/.."
    command     = "${var.python_command} build_image.py --registry ${azurerm_container_registry.main.name} --image ${local.fetch_image} --dockerfile Dockerfile.fetch --context ../app"
  }
}
