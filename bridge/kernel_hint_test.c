// Compile against the same translation unit as the production library. No Wine,
// engine socket or user modules. Check the actual outgoing launch records.
#include "bambuscan_unix_ipc.h"
#include <assert.h>
#include <time.h>
static uint64_t expected[64];
static unsigned pending;
static int mock_call(BsIpcClient *c, uint32_t cmd, const void *p, uint32_t len,
                     uint32_t *status, void **out, uint32_t *size, int *fd) {
    (void)c; (void)out; (void)size; (void)fd;
    if (cmd == BS_CMD_LAUNCH_BATCH) {
        const BsBatchHeader *h = p;
        assert(h->op_count == pending && len == sizeof(*h)+pending*sizeof(BsBatchLaunchOp));
        for (unsigned i=0; i<pending; ++i) {
            BsBatchLaunchOp op;
            memcpy(&op,(const char *)(h+1)+i*sizeof(op),sizeof(op));
            assert(op.kind==BS_BATCH_OP_LAUNCH && op.kernel_handle==expected[i]);
        }
        pending=0;
    } else assert(cmd==BS_CMD_DEVICE_SYNC || cmd==BS_CMD_UNREGISTER_MODULE);
    if (status) *status=BS_OK;
    return 0;
}
#define bs_ipc_call mock_call
#include SOURCE

static ModuleRec *add_module(unsigned id, unsigned count) {
    ModuleRec *m=calloc(1,sizeof(*m));
    m->module_id=m->fatbin_handle=id;
    m->kernels=calloc(count,sizeof(KernelRec));
    m->kernel_count=count;
    for (unsigned i=0;i<count;++i) {
        KernelRec *k=&m->kernels[i];
        char name[40];
        snprintf(name,sizeof(name),"kernel%u",i);
        k->name=strdup(name);
        k->module_id=id;
        k->kernel_handle=id*10000+i;
        k->compile_ok=1;
    }
    g_modules=realloc(g_modules,(g_mod_count+1)*sizeof(*g_modules));
    g_mod_cap=g_mod_count+1;
    g_modules[g_mod_count++]=m;
    return m;
}
static void bind_kernel(ModuleRec *m,unsigned i,uint64_t key) {
    CudartRegisterFuncArgs r={.fatbin_handle=m->fatbin_handle,.host_fun=key,
        .device_name_ptr=(uintptr_t)m->kernels[i].name};
    assert(!unix_register_func(&r) && !r.cuda_err);
}
static void consume(uint64_t key, uint64_t handle) {
    CudartLaunchArgs a={.func=key};
    if (handle) expected[pending++]=handle;
    assert(!unix_launch_kernel(&a));
    assert(a.cuda_err==(handle ? BS_CUDA_SUCCESS : BS_CUDA_ERROR_INVALID_DEVICE_FUNCTION));
}
static void drain(void) {
    assert(!flush_all_streams_locked(1) && !pending);
}
static void correctness(void) {
    ModuleRec *m=add_module(1,512), *alt=add_module(2,4);
    consume(0,0);
    bind_kernel(m,0,0);
    consume(0,10000);
    for (unsigned i=1;i<512;++i) bind_kernel(m,i,16*i);
    for (int i=0;i<4;++i) {
        consume(0,10000);
        consume(16*511,10511);
        consume(0x100000000ULL,0);
    }
    bind_kernel(alt,0,0x100000000ULL);
    for (int i=0;i<50;++i) {
        consume(0x100000000ULL,20000);
        consume(0,10000);
    }
    // Mutate an early record so it shadows a previously cached late record.
    consume(16*511,10511);
    bind_kernel(m,0,16*511);
    consume(16*511,10000);
    consume(0,0);
    bind_kernel(alt,1,16*511);
    consume(16*511,20001);
    alt->kernels[1].compile_ok=0;
    consume(16*511,0);
    drain();
    CudartUnregisterFatbinArgs u={.fatbin_handle=2};
    assert(!unix_unregister_fatbin(&u));
    consume(16*511,10511);
    consume(0x100000000ULL,0);
    for (unsigned j=0;j<12000;++j) {
        uint64_t key=((j*7919u)%600)*16;
        if (!(j%21)) bind_kernel(m,j%512,key);
        KernelRec *ref=NULL;
        for (size_t k=0;k<g_func_map_count;++k)
            if (g_func_map[k]->host_fun==key) { ref=g_func_map[k]; break; }
        consume(key,ref ? ref->kernel_handle : 0);
    }
    drain();
    bind_kernel(m,511,0xdead);
    consume(0xdead,10511);
    drain();
    reset_client_state_locked(0);
    consume(0xdead,10511);
    drain();
    reset_client_state_locked(1);
    consume(16*511,0);
}
#ifdef TEST_INDEX
static void compare_layout(const char *text,const char *const *entries,char *name) {
    KernelRec a={.name=name}, b={.name=name};
    parse_kernel_params_from_ptx(text,&a,NULL);
    parse_kernel_params_from_ptx(text,&b,entries);
    assert(a.param_count==b.param_count);
    for (uint32_t i=0;i<a.param_count;i++) {
        assert(a.params[i].offset==b.params[i].offset);
        assert(a.params[i].size==b.params[i].size);
        assert(a.params[i].can_be_ptr==b.params[i].can_be_ptr);
    }
    free(a.params); free(b.params);
}
static void layouts(void) {
    const char *text=".entrySuffix .entry abcd(.param .u32 n)\n"
        ".visible .entry abc ( .param .u64 p, .param .align 8 .b8 data[32], .param .u16 z)\n"
        ".entry\nabc(.param .u32 different)\n.entry blank()\n.entry broken(";
    assert(!index_ptx_entries(NULL,3));
    assert(!index_ptx_entries(".entry a() .entry b()",2));
    assert(!index_ptx_entries(text,4097));
    assert(!index_ptx_entries(text,1));
    assert(!index_ptx_entries(text,5));
    for (int n=5;n<=7;n++) {
        const char **entries=index_ptx_entries(text,n);
        assert(!!entries==(n>=6));
        char *names[]={"blank","a","abc","abcd","missing","broken","Suffix",""};
        for (size_t i=0;i<sizeof(names)/sizeof(*names);++i) compare_layout(text,entries,names[i]);
        free(entries);
    }
    const char **empty=index_ptx_entries("",4);
    assert(empty && !empty[0]);
    compare_layout("",empty,"none");
    free(empty);
    // A module with many kernels and nontrivial distances between entries.
    char *many=malloc(64*16384);
    assert(many);
    memset(many,' ',64*16384);
    for (unsigned i=0;i<64;i++) {
        char decl[96];
        int bytes=snprintf(decl,sizeof(decl),".entry task%u(.param .u32 a, .param .u64 b)\n",i);
        memcpy(many+i*16384,decl,(size_t)bytes);
    }
    many[64*16384-1]=0;
    const char **entries=index_ptx_entries(many,64);
    assert(entries && !entries[64]);
    for (unsigned i=0;i<64;i++) {
        char name[32];
        snprintf(name,sizeof(name),"task%u",i);
        compare_layout(many,entries,name);
    }
    free(entries); free(many);
}
#endif
int main(void) {
#ifdef TEST_INDEX
    layouts();
#endif
    correctness();
    for (unsigned n=1;n<=512;n*=8) {
        ModuleRec *m=add_module(3,n);
        for (unsigned i=0;i<n;++i) bind_kernel(m,i,16*i);
        for (unsigned r=0;r<6;++r) {
            uint64_t t=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            for (unsigned i=0;i<65536;++i) {
                unsigned index=n-1-i%(n<16?n:16);
                consume(16*index,30000+index);
            }
            uint64_t dt=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-t;
            assert(!pending);
            if (r) printf("%u,%u,%.3f\n",n,r,(double)dt/65536.);
        }
        reset_client_state_locked(1);
    }
    return 0;
}
