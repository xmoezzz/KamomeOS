#ifndef KAMOME_UPSTREAM_IMAGES_H
#define KAMOME_UPSTREAM_IMAGES_H
#include <stddef.h>
const unsigned char *upstream_busybox_image(void);
size_t upstream_busybox_size(void);
size_t upstream_applet_count(void);
const unsigned char *upstream_applet_name(size_t index);
const unsigned char *upstream_libc_test_image(void);
size_t upstream_libc_test_size(void);
const unsigned char *upstream_pthread_test_image(void);
size_t upstream_pthread_test_size(void);
const unsigned char *upstream_yash_image(void);
size_t upstream_yash_size(void);
#endif
