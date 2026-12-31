// Read synthetic or local PTX and entry names on stdin. Emit counts and
// timings only. baseline.inc comes from the unmodified fair build.
#include "indexed.c"
#include "baseline.inc"
#include <assert.h>
#include <time.h>

static uint64_t ticks(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void release_layout(KernelRec *k) {
    free(k->params);
    k->params=NULL;
    k->param_count=0;
}
int main(void) {
    unsigned n,len;
    while (scanf("%u %u",&n,&len)==2) {
        assert(getchar()=='\n' && n>0 && n<=4096 && len>0 && len<=128u*1024*1024);
        char *text=calloc(len+1,1);
        assert(text && fread(text,1,len,stdin)==len);
        KernelRec *base=calloc(n,sizeof(*base)), *test=calloc(n,sizeof(*test));
        assert(base && test);
        for (unsigned i=0;i<n;i++) {
            size_t size=0;
            ssize_t r=getline(&base[i].name,&size,stdin);
            assert(r>1 && base[i].name[r-1]=='\n');
            base[i].name[r-1]=0;
            test[i].name=base[i].name;
        }
        unsigned used=0;
        for (int r=0;r<5;r++) {
            uint64_t times[2]={0};
            for (int j=0;j<2;j++) {
                int indexed=(r+j)&1;
                uint64_t t=ticks();
                if (indexed) {
                    const char **positions=index_ptx_entries(text,n);
                    used=positions!=NULL;
                    for (unsigned i=0;i<n;i++) parse_kernel_params_from_ptx(text,&test[i],positions);
                    free(positions);
                } else {
                    for (unsigned i=0;i<n;i++) baseline_parse(text,&base[i]);
                }
                times[indexed]=ticks()-t;
            }
            unsigned params=0;
            for (unsigned i=0;i<n;i++) {
                assert(base[i].param_count==test[i].param_count);
                params+=base[i].param_count;
                for (unsigned k=0;k<base[i].param_count;k++) {
                    ParamLayout *a=&base[i].params[k], *b=&test[i].params[k];
                    assert(a->size==b->size && a->offset==b->offset && a->can_be_ptr==b->can_be_ptr);
                }
                release_layout(&base[i]);
                release_layout(&test[i]);
            }
            if (r) printf("%d,%u,%u,%u,%llu,%llu\n",r,n,params,used,times[0],times[1]);
        }
        for (unsigned i=0;i<n;i++) free(base[i].name);
        free(text);free(test);free(base);
    }
    return ferror(stdin) || !feof(stdin);
}
