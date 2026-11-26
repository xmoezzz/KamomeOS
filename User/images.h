#ifndef KAMOME_USER_IMAGES_H
#define KAMOME_USER_IMAGES_H
#include <stddef.h>
const unsigned char *user_posix_test_image(void);
size_t user_posix_test_size(void);
const unsigned char *user_exec_child_image(void);
size_t user_exec_child_size(void);
const unsigned char *user_fault_test_image(void);
size_t user_fault_test_size(void);
const unsigned char *user_signal_test_image(void);
size_t user_signal_test_size(void);
const unsigned char *user_ipc_test_image(void);
size_t user_ipc_test_size(void);
#endif
