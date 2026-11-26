#include "images.h"
extern const unsigned char user_posix_test_start[],user_posix_test_end[];
extern const unsigned char user_exec_child_start[],user_exec_child_end[];
extern const unsigned char user_fault_test_start[],user_fault_test_end[];
extern const unsigned char user_signal_test_start[],user_signal_test_end[];
const unsigned char *user_posix_test_image(void){return user_posix_test_start;}
size_t user_posix_test_size(void){return (size_t)(user_posix_test_end-user_posix_test_start);}
const unsigned char *user_exec_child_image(void){return user_exec_child_start;}
size_t user_exec_child_size(void){return (size_t)(user_exec_child_end-user_exec_child_start);}
const unsigned char *user_fault_test_image(void){return user_fault_test_start;}
size_t user_fault_test_size(void){return (size_t)(user_fault_test_end-user_fault_test_start);}
const unsigned char *user_signal_test_image(void){return user_signal_test_start;}
size_t user_signal_test_size(void){return (size_t)(user_signal_test_end-user_signal_test_start);}

extern const unsigned char user_ipc_test_start[],user_ipc_test_end[];
const unsigned char *user_ipc_test_image(void){return user_ipc_test_start;}
size_t user_ipc_test_size(void){return (size_t)(user_ipc_test_end-user_ipc_test_start);}
