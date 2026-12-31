// Windows path smoke test. Uses only synthetic empty files in a private prefix.
// Output is ACP followed by one status per path. 0 = both lookups succeed,
// 1 = lossy conversion, 2 = narrow lookup failed, 9 = missing fixture.
typedef unsigned short W;
typedef unsigned int U;
__declspec(dllimport) U GetACP(void);
__declspec(dllimport) U GetFileAttributesA(const char *);
__declspec(dllimport) U GetFileAttributesW(const W *);
__declspec(dllimport) int WideCharToMultiByte(U, U,const W*, int, char*,int,const char*,int*);
__declspec(dllimport) void ExitProcess(U);
__declspec(dllimport) void *GetStdHandle(int);
__declspec(dllimport) int WriteFile(void*,const void*,U,U*,void*);
static void number(U x) {
    char buf[16]; int i=15; U bytes; buf[i]=' ';
    do {buf[--i]='0'+x%10; x/=10;} while(x);
    WriteFile(GetStdHandle(-11),buf+i,16-i,&bytes,0);
}
static U test(const W *name) {
    char buf[512]; int loss=0;
    int len=WideCharToMultiByte(0,GetACP()==65001 ? 0:0x400,name,-1,buf,sizeof(buf),0,GetACP()==65001 ? 0:&loss);
    if(GetFileAttributesW(name)==0xffffffff) return 9;
    if(!len||loss) return 1;
    return GetFileAttributesA(buf)==0xffffffff ? 2:0;
}
void start(void) {
    number(GetACP());
    number(test(L"C:\\Projects\\tmp\\Project_001\\project.bsp"));
    number(test(L"C:\\Projects\\tmp\\c中文名\\project.bsp"));
    number(test(L"C:\\Projects\\tmp\\中文 手柄01\\project.bsp"));
    number(test(L"C:\\Projects\\tmp\\手柄\U0001F3AE\\project.bsp"));
    ExitProcess(0);
}
