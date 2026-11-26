#ifndef KAMOME_SYSTEM_IMAGES_H
#define KAMOME_SYSTEM_IMAGES_H
#include <stddef.h>
const unsigned char *system_init_image(void); size_t system_init_size(void);
const unsigned char *system_initctl_image(void); size_t system_initctl_size(void);
const unsigned char *system_init_test_image(void); size_t system_init_test_size(void);
const unsigned char *system_init_config_image(void); size_t system_init_config_size(void);
const unsigned char *system_rc_image(void); size_t system_rc_size(void);
const unsigned char *system_timer_test_image(void); size_t system_timer_test_size(void);
const unsigned char *system_mmap_test_image(void); size_t system_mmap_test_size(void);
const unsigned char *system_linux_memory_test_image(void); size_t system_linux_memory_test_size(void);
const unsigned char *system_process_control_test_image(void); size_t system_process_control_test_size(void);
const unsigned char *system_netlink_test_image(void); size_t system_netlink_test_size(void);
const unsigned char *system_namespace_test_image(void); size_t system_namespace_test_size(void);
const unsigned char *system_filesystem_test_image(void); size_t system_filesystem_test_size(void);
const unsigned char *system_device_test_image(void); size_t system_device_test_size(void);
const unsigned char *system_nsfs_test_image(void); size_t system_nsfs_test_size(void);
const unsigned char *system_mqueue_test_image(void); size_t system_mqueue_test_size(void);
const unsigned char *system_exec_test_image(void); size_t system_exec_test_size(void);
const unsigned char *system_seqpacket_test_image(void); size_t system_seqpacket_test_size(void);
const unsigned char *system_devpts_test_image(void); size_t system_devpts_test_size(void);
const unsigned char *system_proc_task_test_image(void); size_t system_proc_task_test_size(void);
#endif
