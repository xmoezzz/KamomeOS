#ifndef KAMOME_DOCKER_IMAGES_H
#define KAMOME_DOCKER_IMAGES_H
#include <stddef.h>
#include <stdint.h>
#define DOCKER_ASSET_DECL(name) const uint8_t *docker_##name##_image(void); size_t docker_##name##_size(void);
DOCKER_ASSET_DECL(config)
DOCKER_ASSET_DECL(rootfs)
DOCKER_ASSET_DECL(start)
DOCKER_ASSET_DECL(smoke)
#undef DOCKER_ASSET_DECL
#define KAMOME_DOCKER_IMAGE(name) \
    const uint8_t *docker_##name##_image(void); \
    size_t docker_##name##_size(void)
KAMOME_DOCKER_IMAGE(cli);
KAMOME_DOCKER_IMAGE(daemon);
KAMOME_DOCKER_IMAGE(containerd);
KAMOME_DOCKER_IMAGE(shim);
KAMOME_DOCKER_IMAGE(runc);
KAMOME_DOCKER_IMAGE(init);
KAMOME_DOCKER_IMAGE(proxy);
KAMOME_DOCKER_IMAGE(ctr);
#undef KAMOME_DOCKER_IMAGE
#endif
