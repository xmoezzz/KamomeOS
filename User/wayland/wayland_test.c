#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "wayland-client.h"
#include "wayland-server.h"
#include "wayland-version.h"

/* The transport, protocol dispatch, generated bindings, object map, shm pool,
 * and event loop are the unmodified upstream libraries. This test implements
 * only a tiny compositor protocol endpoint, not a desktop compositor. */
static void failure(const char *test,int line) {
    fprintf(stderr,"FAIL WAYLAND line=%d errno=%d check=%s\n",line,errno,test);
    fflush(stderr);_exit(1);
}
#define CHECK(test) do { if(!(test))failure(#test,__LINE__); } while(0)

enum { width=4, height=2, stride=width*4, pool_bytes=4096 };
static const uint32_t client_magic=0xff123456u,server_magic=0xffabcdefu;
static struct wl_display *server;
static unsigned int commits,client_destroyed;

struct test_surface { struct wl_resource *buffer,*frame; };
static void destroy_resource(struct wl_client *client,struct wl_resource *resource) {
    (void)client;wl_resource_destroy(resource);
}
static void surface_free(struct wl_resource *resource) {
    struct test_surface *surface=wl_resource_get_user_data(resource);
    if(surface->frame)wl_resource_destroy(surface->frame);
    free(surface);
}
static void surface_attach(struct wl_client *client,struct wl_resource *resource,
                           struct wl_resource *buffer,int32_t x,int32_t y) {
    (void)client;CHECK(x==0 && y==0);
    struct test_surface *surface=wl_resource_get_user_data(resource);
    surface->buffer=buffer;
}
static void surface_damage(struct wl_client *client,struct wl_resource *resource,
                           int32_t x,int32_t y,int32_t w,int32_t h) {
    (void)client;(void)resource;CHECK(x==0 && y==0 && w==width && h==height);
}
static void surface_frame(struct wl_client *client,struct wl_resource *resource,uint32_t id) {
    struct test_surface *surface=wl_resource_get_user_data(resource);CHECK(!surface->frame);
    surface->frame=wl_resource_create(client,&wl_callback_interface,1,id);CHECK(surface->frame);
}
static void surface_region(struct wl_client *client,struct wl_resource *resource,struct wl_resource *region) {
    (void)client;(void)resource;CHECK(region==NULL);
}
static void surface_commit(struct wl_client *client,struct wl_resource *resource) {
    (void)client;struct test_surface *surface=wl_resource_get_user_data(resource);
    CHECK(surface->buffer && commits==0);
    struct wl_shm_buffer *buffer=wl_shm_buffer_get(surface->buffer);CHECK(buffer);
    CHECK(wl_shm_buffer_get_width(buffer)==width && wl_shm_buffer_get_height(buffer)==height);
    CHECK(wl_shm_buffer_get_stride(buffer)==stride && wl_shm_buffer_get_format(buffer)==WL_SHM_FORMAT_XRGB8888);
    wl_shm_buffer_begin_access(buffer);
    uint32_t *pixels=wl_shm_buffer_get_data(buffer);CHECK(pixels);
    for(int i=0;i<width*height;i++)CHECK(pixels[i]==client_magic+(uint32_t)i);
    /* A test-only acknowledgement in the shared mapping proves that both
     * processes map one live backing object rather than copied file bytes. */
    pixels[0]=server_magic;
    wl_shm_buffer_end_access(buffer);
    wl_buffer_send_release(surface->buffer);
    if(surface->frame) {
        wl_callback_send_done(surface->frame,1234);
        wl_resource_destroy(surface->frame);surface->frame=NULL;
    }
    commits++;
}
static void surface_transform(struct wl_client *client,struct wl_resource *resource,int32_t transform) {
    (void)client;(void)resource;CHECK(transform==WL_OUTPUT_TRANSFORM_NORMAL);
}
static void surface_scale(struct wl_client *client,struct wl_resource *resource,int32_t scale) {
    (void)client;(void)resource;CHECK(scale==1);
}
static const struct wl_surface_interface surface_implementation={
    .destroy=destroy_resource,.attach=surface_attach,.damage=surface_damage,.frame=surface_frame,
    .set_opaque_region=surface_region,.set_input_region=surface_region,.commit=surface_commit,
    .set_buffer_transform=surface_transform,.set_buffer_scale=surface_scale,.damage_buffer=surface_damage,
};
static void compositor_surface(struct wl_client *client,struct wl_resource *compositor,uint32_t id) {
    struct wl_resource *resource=wl_resource_create(client,&wl_surface_interface,wl_resource_get_version(compositor),id);
    struct test_surface *surface=calloc(1,sizeof(*surface));CHECK(resource && surface);
    wl_resource_set_implementation(resource,&surface_implementation,surface,surface_free);
}
static void compositor_region(struct wl_client *client,struct wl_resource *resource,uint32_t id) {
    (void)client;(void)resource;(void)id;CHECK(!"region creation is outside this test protocol");
}
static const struct wl_compositor_interface compositor_implementation={compositor_surface,compositor_region};
static void bind_compositor(struct wl_client *client,void *data,uint32_t version,uint32_t id) {
    (void)data;
    struct wl_resource *resource=wl_resource_create(client,&wl_compositor_interface,version<4?version:4,id);CHECK(resource);
    wl_resource_set_implementation(resource,&compositor_implementation,NULL,NULL);
}
static void destroyed(struct wl_listener *listener,void *data) {
    (void)data;wl_list_remove(&listener->link);client_destroyed++;
}
static int timer_ready(void *data) { (*(unsigned int *)data)++;return 0; }
static void test_timer(struct wl_event_loop *loop) {
    unsigned int fired=0;
    struct timespec before,after;
    struct wl_event_source *timer=wl_event_loop_add_timer(loop,timer_ready,&fired);CHECK(timer);
    CHECK(clock_gettime(CLOCK_MONOTONIC,&before)==0);
    CHECK(wl_event_source_timer_update(timer,10)==0);
    for(int attempt=0;attempt<4 && !fired;attempt++)CHECK(wl_event_loop_dispatch(loop,1000)>=0);
    CHECK(fired==1 && clock_gettime(CLOCK_MONOTONIC,&after)==0);
    int64_t elapsed=(after.tv_sec-before.tv_sec)*1000000000L+after.tv_nsec-before.tv_nsec;
    CHECK(elapsed>=10000000);
    CHECK(wl_event_source_timer_update(timer,0)==0 && wl_event_source_remove(timer)==0);
    puts("PASS WAYLAND upstream timerfd event source and absolute deadline");fflush(stdout);
}

struct test_client {
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    bool format,release,frame;
};
static void shm_format(void *data,struct wl_shm *shm,uint32_t format) {
    (void)shm;struct test_client *client=data;if(format==WL_SHM_FORMAT_XRGB8888)client->format=true;
}
static const struct wl_shm_listener shm_listener={shm_format};
static void registry_global(void *data,struct wl_registry *registry,uint32_t id,const char *name,uint32_t version) {
    struct test_client *client=data;
    if(strcmp(name,"wl_compositor")==0) {
        client->compositor=wl_registry_bind(registry,id,&wl_compositor_interface,version<4?version:4);CHECK(client->compositor);
    } else if(strcmp(name,"wl_shm")==0) {
        client->shm=wl_registry_bind(registry,id,&wl_shm_interface,1);CHECK(client->shm);
        CHECK(wl_shm_add_listener(client->shm,&shm_listener,client)==0);
    }
}
static void registry_remove(void *data,struct wl_registry *registry,uint32_t name) { (void)data;(void)registry;(void)name; }
static const struct wl_registry_listener registry_listener={registry_global,registry_remove};
static void buffer_release(void *data,struct wl_buffer *buffer) { (void)buffer;((struct test_client *)data)->release=true; }
static const struct wl_buffer_listener buffer_listener={buffer_release};
static void frame_done(void *data,struct wl_callback *callback,uint32_t milliseconds) {
    CHECK(milliseconds==1234);((struct test_client *)data)->frame=true;wl_callback_destroy(callback);
}
static const struct wl_callback_listener callback_listener={frame_done};

static void run_client(int socket,bool core_only) {
    struct test_client client={0};
    struct wl_display *display=wl_display_connect_to_fd(socket);CHECK(display);
    struct wl_registry *registry=wl_display_get_registry(display);CHECK(registry);
    CHECK(wl_registry_add_listener(registry,&registry_listener,&client)==0);
    CHECK(wl_display_roundtrip(display)>=0 && client.compositor && client.shm);
    CHECK(wl_display_roundtrip(display)>=0 && client.format);
    puts("PASS WAYLAND upstream registry, generated bindings, sync roundtrip");fflush(stdout);
    if(!core_only) {
        int fd=memfd_create("wayland-shared-pixels",MFD_CLOEXEC|MFD_ALLOW_SEALING);CHECK(fd>=0);
        CHECK(ftruncate(fd,pool_bytes)==0 && fcntl(fd,F_ADD_SEALS,F_SEAL_SHRINK)==0);
        uint32_t *pixels=mmap(NULL,pool_bytes,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);CHECK(pixels!=MAP_FAILED);
        for(int i=0;i<width*height;i++)pixels[i]=client_magic+(uint32_t)i;
        struct wl_shm_pool *pool=wl_shm_create_pool(client.shm,fd,pool_bytes);CHECK(pool);
        /* libwayland retains its own fd until sendmsg transfers it. Closing the
         * caller's fd here also exercises the actual upstream ownership code. */
        CHECK(close(fd)==0);
        struct wl_buffer *buffer=wl_shm_pool_create_buffer(pool,0,width,height,stride,WL_SHM_FORMAT_XRGB8888);CHECK(buffer);
        CHECK(wl_buffer_add_listener(buffer,&buffer_listener,&client)==0);
        struct wl_surface *surface=wl_compositor_create_surface(client.compositor);CHECK(surface);
        wl_surface_attach(surface,buffer,0,0);
        wl_surface_damage_buffer(surface,0,0,width,height);
        struct wl_callback *frame=wl_surface_frame(surface);CHECK(frame);
        CHECK(wl_callback_add_listener(frame,&callback_listener,&client)==0);
        wl_surface_commit(surface);
        CHECK(wl_display_roundtrip(display)>=0 && client.release && client.frame && pixels[0]==server_magic);
        for(int i=1;i<width*height;i++)CHECK(pixels[i]==client_magic+(uint32_t)i);
        puts("PASS WAYLAND SCM_RIGHTS, wl_shm pool, live shared pixels, frame and release");fflush(stdout);
        wl_surface_destroy(surface);wl_buffer_destroy(buffer);wl_shm_pool_destroy(pool);
        CHECK(wl_display_roundtrip(display)>=0);
        CHECK(munmap(pixels,pool_bytes)==0);
    }
    wl_shm_destroy(client.shm);wl_compositor_destroy(client.compositor);wl_registry_destroy(registry);
    CHECK(wl_display_flush(display)>=0);wl_display_disconnect(display);
}

int main(int argc,char **argv) {
    bool core_only=argc==2 && strcmp(argv[1],"--core-only")==0;
    printf("Wayland upstream %s, libffi 3.4.6, static musl, AArch64\n",WAYLAND_VERSION);fflush(stdout);
    server=wl_display_create();CHECK(server && wl_display_init_shm(server)==0);
    test_timer(wl_display_get_event_loop(server));
    CHECK(wl_global_create(server,&wl_compositor_interface,4,NULL,bind_compositor));
    int sockets[2];CHECK(socketpair(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0,sockets)==0);
    pid_t child=fork();CHECK(child>=0);
    if(child==0) {
        CHECK(close(sockets[0])==0);wl_display_destroy(server);
        run_client(sockets[1],core_only);_exit(0);
    }
    CHECK(close(sockets[1])==0);
    struct wl_client *client=wl_client_create(server,sockets[0]);CHECK(client);
    struct wl_listener listener={.notify=destroyed};wl_client_add_destroy_listener(client,&listener);
    struct wl_event_loop *loop=wl_display_get_event_loop(server);CHECK(loop);
    for(unsigned int iteration=0;iteration<100 && !client_destroyed;iteration++) {
        wl_display_flush_clients(server);
        CHECK(wl_event_loop_dispatch(loop,1000)>=0);
    }
    CHECK(client_destroyed==1 && commits==(core_only?0u:1u));
    int status=-1;CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
    wl_display_destroy(server);
    puts("PASS WAYLAND server dispatch, client lifecycle, resource teardown");
    puts(core_only?"WAYLAND CORE PASS":"WAYLANDTEST PASS");fflush(stdout);return 0;
}
