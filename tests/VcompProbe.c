// Exercise Wine's actual x64 OpenMP runtime with no scanner or scan data.
// A nested serial loop can run concurrently with unrelated serial loops.
// Every chunk boundary and every index is checked, including uneven tails.
#define IMPORT __declspec(dllimport)
typedef unsigned int U;
typedef unsigned long long Tick;
IMPORT void ExitProcess(U);
IMPORT int QueryPerformanceCounter(Tick *);
IMPORT int QueryPerformanceFrequency(Tick *);
IMPORT void *GetStdHandle(int);
IMPORT int WriteFile(void *,const void *,U,U *,void *);
IMPORT void _vcomp_fork(int,int,void (*)(void),...);
IMPORT void _vcomp_for_dynamic_init(U,U,U,int,U);
IMPORT int _vcomp_for_dynamic_next(U *,U *);
IMPORT void _vcomp_barrier(void);
IMPORT void omp_set_num_threads(int);
IMPORT int omp_get_num_threads(void);
IMPORT int omp_get_thread_num(void);

enum { N=1025, teams=8, rounds=16 };
static U visits[teams][rounds][N];
static void check(int ok) { if (!ok) ExitProcess(2); }
static void serial(void) {
    U a,b;
    check(omp_get_num_threads()==1);
    for (U flags=2; flags<=3; ++flags) {
        _vcomp_for_dynamic_init(flags,3080,6,3,7);
        for (U i=0;i<N;) {
            U n=(flags==3 || N-i<7) ? N-i : 7;
            check(_vcomp_for_dynamic_next(&a,&b));
            check(a==3080-i*3 && b==(i+n==N ? 6 : a-(n-1)*3));
            i+=n;
        }
        check(!_vcomp_for_dynamic_next(&a,&b));
    }
    _vcomp_for_dynamic_init(0x42,4,4,1,1);
    check(_vcomp_for_dynamic_next(&a,&b) && a==4 && b==4);
    check(!_vcomp_for_dynamic_next(&a,&b));
    _vcomp_for_dynamic_init(0x42,0,42,0,1);
    check(!_vcomp_for_dynamic_next(&a,&b));
}
static void parallel(void) {
    U a,b,id=omp_get_thread_num();
    check(omp_get_num_threads()==teams && id<teams);
    for (U r=0;r<rounds;++r) {
        _vcomp_for_dynamic_init(0x42+(r&1),0,N-1,1,5);
        while (_vcomp_for_dynamic_next(&a,&b)) {
            check(a<=b && b<N);
            for (U i=a;i<=b;++i) visits[id][r][i]++;
            if (a%13==0) _vcomp_fork(0,0,serial);
        }
        if (r%4==3) _vcomp_barrier(); // also exercise nowait transitions
    }
}
static void inner(void) {
    U a,b;
    check(omp_get_num_threads()==1);
    _vcomp_for_dynamic_init(0x42,0,65535,1,1);
    for (U i=0;i<65536;++i)
        check(_vcomp_for_dynamic_next(&a,&b) && a==i && b==i);
    check(!_vcomp_for_dynamic_next(&a,&b));
}
static void outer(void) {
    for (int j=0;j<4;++j) _vcomp_fork(1,0,inner);
}
void start(void) {
    Tick freq,begin=0,end;
    serial();
    omp_set_num_threads(teams);
    _vcomp_fork(1,0,parallel);
    for (U r=0;r<rounds;++r)
        for (U i=0;i<N;++i) {
            U sum=0;
            for (U t=0;t<teams;++t) sum+=visits[t][r][i];
            check(sum==1);
        }
    check(QueryPerformanceFrequency(&freq) && QueryPerformanceCounter(&begin));
    _vcomp_fork(1,0,outer);
    check(QueryPerformanceCounter(&end));
    U us=(U)((end-begin)*1000000/freq),written;
    char buf[16];
    int i=16;
    do { buf[--i]='0'+us%10; us/=10; } while(us);
    WriteFile(GetStdHandle(-11),buf+i,16-i,&written,0);
    ExitProcess(0);
}
