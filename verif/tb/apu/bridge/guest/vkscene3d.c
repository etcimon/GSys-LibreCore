// SPDX-License-Identifier: MIT
// vkscene3d — G2 guest proof: a lit 3D Vulkan 1.4 environment rendered
// offscreen to R8G8B8A8_UNORM + D32_SFLOAT, read back and written as a
// binary PPM.  One graphics pipeline runs vs_scene3d + fs_scene3d with
// a 128-byte push-constant block { mat4 mvp; mat4 model; }; four draws
// place a checkered ground plane, a rotated cube, a square pyramid and
// a floating octahedron under a pinhole camera.
//
//   gcc -O2 -o vkscene3d vkscene3d.c -lvulkan -lm && \
//       ./vkscene3d vs_scene3d.spv fs_scene3d.spv \
//           --width 320 --height 240 --out scene3d.ppm
//
// Exit 0 + "G6LC_VKSCENE3D_PASS ..." on success.
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <vulkan/vulkan.h>

#define MAX_VERTS 4096
#define MAX_OBJS  16

typedef float mat4[16];                 /* column-major m[col*4+row] */
typedef struct { float p[3], n[3], c[3], uv[2]; } Vert; /* 44 B */
typedef struct { int first, count; mat4 model; } Obj;

static int    W = 256, H = 256;
static int    SSAA = 1;                    /* 1 = native, 2 = 2x2 SSAA */
static const char *out_path = "scene3d.ppm";
static const char *dev_want = "any";
/* world->uv offset for the ground checker (floor spans x,z in [-14,..]). */
static float  g_uv_off = 14.0f;

static void chk(VkResult r, const char *what)
{
    if (r != VK_SUCCESS) { printf("FAIL: %s -> %d\n", what, (int)r); exit(1); }
}
static uint32_t *spv_load(const char *path, long *n)
{
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(1); }
    fseek(f, 0, SEEK_END); *n = ftell(f); rewind(f);
    uint32_t *w = malloc(*n);
    if (fread(w, 1, *n, f) != (size_t)*n) { perror("spv read"); exit(1); }
    fclose(f); return w;
}

/* ---------------- column-major mat4 helpers -------------------- */
static void v3sub(const float a[3], const float b[3], float o[3])
{ o[0]=a[0]-b[0]; o[1]=a[1]-b[1]; o[2]=a[2]-b[2]; }
static void v3cross(const float a[3], const float b[3], float o[3])
{ o[0]=a[1]*b[2]-a[2]*b[1]; o[1]=a[2]*b[0]-a[0]*b[2]; o[2]=a[0]*b[1]-a[1]*b[0]; }
static float v3dot(const float a[3], const float b[3])
{ return a[0]*b[0]+a[1]*b[1]+a[2]*b[2]; }
static float v3len(const float a[3]) { return sqrtf(v3dot(a,a)); }
static void v3norm(float a[3]) { float l=v3len(a); if(l>0){a[0]/=l;a[1]/=l;a[2]/=l;} }

static void m4_zero(mat4 m) { memset(m, 0, 64); }
static void m4_ident(mat4 m) { m4_zero(m); m[0]=m[5]=m[10]=m[15]=1.0f; }
static void m4_mul(const mat4 a, const mat4 b, mat4 o)
{
    float t[16];
    for (int c=0;c<4;c++) for (int r=0;r<4;r++) {
        float s=0; for (int k=0;k<4;k++) s += a[k*4+r]*b[c*4+k];
        t[c*4+r]=s;
    }
    memcpy(o,t,64);
}
static void m4_translate(mat4 m, float x, float y, float z)
{ m4_ident(m); m[12]=x; m[13]=y; m[14]=z; }
static void m4_rotY(mat4 m, float rad)
{ m4_ident(m); float c=cosf(rad),s=sinf(rad); m[0]=c; m[2]=-s; m[8]=s; m[10]=c; }
static void m4_rotX(mat4 m, float rad)
{ m4_ident(m); float c=cosf(rad),s=sinf(rad); m[5]=c; m[6]=s; m[9]=-s; m[10]=c; }

/* lookAt: eye,target,up -> world->view (camera looks down -Z). */
static void m4_lookat(mat4 m, const float eye[3], const float tgt[3],
                      const float up[3])
{
    float f[3], s[3], u[3], t[3];
    v3sub(tgt, eye, f); v3norm(f);
    v3cross(f, up, s); v3norm(s);
    v3cross(s, f, u);
    m[0]=s[0]; m[1]=u[0]; m[2]=-f[0]; m[3]=0;
    m[4]=s[1]; m[5]=u[1]; m[6]=-f[1]; m[7]=0;
    m[8]=s[2]; m[9]=u[2]; m[10]=-f[2]; m[11]=0;
    m[12]=-v3dot(s,eye); m[13]=-v3dot(u,eye); m[14]=v3dot(f,eye); m[15]=1;
    (void)t;
}

/* Vulkan perspective: x,y NDC, z in [0,1]; proj[1][1] negated for the
 * Y-down framebuffer convention (keeps world-CCW == fb-CCW). */
static void m4_persp(mat4 m, float fovy_rad, float aspect,
                     float zn, float zf)
{
    m4_zero(m);
    float f = 1.0f / tanf(fovy_rad * 0.5f);
    m[0]=f/aspect;  m[5]=-f;
    m[10]=zf/(zn-zf); m[11]=-1.0f;
    m[14]=zf*zn/(zn-zf); m[15]=1.0f;
}

/* ---------------- geometry emission ---------------------------- */
static Vert *verts; static int nv, vcap;
static Obj  objs[MAX_OBJS]; static int nobj;

static void pushv(float px,float py,float pz,
                  float nx,float ny,float nz,
                  float r,float g,float b,float u,float v)
{
    if (nv>=vcap) { fprintf(stderr,"vert overflow\n"); exit(1); }
    Vert *t=&verts[nv++];
    t->p[0]=px;t->p[1]=py;t->p[2]=pz;
    t->n[0]=nx;t->n[1]=ny;t->n[2]=nz;
    t->c[0]=r;t->c[1]=g;t->c[2]=b;
    t->uv[0]=u;t->uv[1]=v;
}

/* Emit one triangle, auto-orienting winding so the face normal points
 * away from `interior` (a point inside the object, local coords).  Flat
 * face normal; uv = (-1,-1) for objects, (x+6,z+6) for the ground. */
static void emit_tri(const float p0[3],const float p1[3],const float p2[3],
                     const float interior[3], const float col[3], int ground)
{
    float e1[3],e2[3],g[3],fc[3],d[3];
    v3sub((float*)p1,(float*)p0,e1); v3sub((float*)p2,(float*)p0,e2);
    v3cross(e1,e2,g);
    for(int i=0;i<3;i++) fc[i]=(p0[i]+p1[i]+p2[i])/3.0f;
    for(int i=0;i<3;i++) d[i]=fc[i]-interior[i];
    float *A=(float*)p0,*B=(float*)p1,*C=(float*)p2;
    if (v3dot(g,d) < 0) { B=(float*)p2; C=(float*)p1; }
    float f1[3],f2[3],fn[3];
    v3sub(B,A,f1); v3sub(C,A,f2); v3cross(f1,f2,fn); v3norm(fn);
    const float *P[3]={A,B,C};
    for (int i=0;i<3;i++) {
        const float *q=P[i];
        float u=-1.0f,v=-1.0f;
        if (ground) { u=q[0]+g_uv_off; v=q[2]+g_uv_off; }
        pushv(q[0],q[1],q[2],fn[0],fn[1],fn[2],
              col[0],col[1],col[2],u,v);
    }
}
/* emit a quad (4 corners, any order) as two triangles */
static void emit_quad(const float c0[3],const float c1[3],
                      const float c2[3],const float c3[3],
                      const float interior[3], const float col[3], int ground)
{
    emit_tri(c0,c1,c2,interior,col,ground);
    emit_tri(c0,c2,c3,interior,col,ground);
}

/* Emit an axis-aligned box centred at local (cx,cy,cz), full dims
 * (dx,dy,dz).  col[f] is the albedo for face f in order
 * {+Y,-Y,+Z,-Z,+X,-X}; the box centre is the interior point so winding
 * auto-orients outward.  The -Y (bottom) face is omitted: every box in
 * the scene sits on the y=0 terrace and is only ever viewed from above,
 * so that down-facing quad is backface-culled regardless — dropping it
 * keeps the vertex budget inside the ~200-400 target. */
static void emit_box_local(float cx,float cy,float cz,
                           float dx,float dy,float dz,
                           const float col[6][3])
{
    float hx=dx*0.5f, hy=dy*0.5f, hz=dz*0.5f;
    float ic[3]={cx,cy,cz};
    float c[2][2][2][3];
    for(int sx=0;sx<2;sx++)for(int sy=0;sy<2;sy++)for(int sz=0;sz<2;sz++){
        c[sx][sy][sz][0]=cx+(sx?hx:-hx);
        c[sx][sy][sz][1]=cy+(sy?hy:-hy);
        c[sx][sy][sz][2]=cz+(sz?hz:-hz);
    }
    emit_quad(c[0][1][0],c[1][1][0],c[1][1][1],c[0][1][1],ic,col[0],0); /* +Y */
    emit_quad(c[0][0][1],c[1][0][1],c[1][1][1],c[0][1][1],ic,col[2],0); /* +Z */
    emit_quad(c[0][0][0],c[1][0][0],c[1][1][0],c[0][1][0],ic,col[3],0); /* -Z */
    emit_quad(c[1][0][0],c[1][0][1],c[1][1][1],c[1][1][0],ic,col[4],0); /* +X */
    emit_quad(c[0][0][0],c[0][0][1],c[0][1][1],c[0][1][0],ic,col[5],0); /* -X */
}
/* uniform-albedo box (stone pillars/monoliths): one colour, the face
 * normals still give per-face Lambertian shading in the fragment stage. */
static void emit_box_solid(float cx,float cy,float cz,
                           float dx,float dy,float dz,const float col[3])
{
    float c6[6][3];
    for(int i=0;i<6;i++){c6[i][0]=col[0];c6[i][1]=col[1];c6[i][2]=col[2];}
    emit_box_local(cx,cy,cz,dx,dy,dz,c6);
}
/* regular octahedron centred on the local origin, radius r, 8 faces. */
static void emit_octa_local(float r,const float col[8][3])
{
    float ic[3]={0,0,0};
    float Xp[3]={r,0,0},Xm[3]={-r,0,0},Yp[3]={0,r,0},Ym[3]={0,-r,0},
          Zp[3]={0,0,r},Zm[3]={0,0,-r};
    float *xs[2]={Xm,Xp},*ys[2]={Ym,Yp},*zs[2]={Zm,Zp};
    int k=0;
    for(int xi=0;xi<2;xi++)for(int yi=0;yi<2;yi++)for(int zi=0;zi<2;zi++)
        emit_tri(xs[xi],ys[yi],zs[zi],ic,col[k++],0);
}
/* square pyramid: base y=0 half-width hw, apex (0,hh,0), 4 sloped faces. */
static void emit_pyramid_local(float hw,float hh,const float col[4][3])
{
    float ic[3]={0,hh*0.30f,0};
    float ap[3]={0,hh,0};
    float bs[4][3]={{-hw,0,hw},{hw,0,hw},{hw,0,-hw},{-hw,0,-hw}};
    for(int i=0;i<4;i++) emit_tri(bs[i],bs[(i+1)&3],ap,ic,col[i],0);
}

static void obj_end(void) { objs[nobj-1].count = nv - objs[nobj-1].first; }

/* ---------------- Vulkan plumbing ------------------------------ */
int main(int argc, char **argv)
{
    const char *vs_path=NULL, *fs_path=NULL;
    for (int i=1;i<argc;i++) {
        if (!strcmp(argv[i],"--width")  && i+1<argc) W=atoi(argv[++i]);
        else if (!strcmp(argv[i],"--height") && i+1<argc) H=atoi(argv[++i]);
        else if (!strcmp(argv[i],"--ssaa")   && i+1<argc) SSAA=atoi(argv[++i]);
        else if (!strcmp(argv[i],"--out")    && i+1<argc) out_path=argv[++i];
        else if (!strcmp(argv[i],"--device") && i+1<argc) dev_want=argv[++i];
        else if (argv[i][0]!='-') {
            if (!vs_path) vs_path=argv[i];
            else if (!fs_path) fs_path=argv[i];
        }
    }
    if (SSAA!=1 && SSAA!=2){fprintf(stderr,"--ssaa must be 1 or 2\n");return 1;}
    if (!vs_path) vs_path="vs_scene3d.spv";
    if (!fs_path) fs_path="fs_scene3d.spv";
    /* internal render resolution: SSAA x SSAA box-filtered down to W*H */
    int RW=W*SSAA, RH=H*SSAA;
    long vs_n,fs_n;
    uint32_t *vs=spv_load(vs_path,&vs_n), *fs=spv_load(fs_path,&fs_n);

    /* ---- instance (Vulkan 1.4 when the loader offers it) -------- */
    uint32_t loader_ver=VK_API_VERSION_1_0;
    PFN_vkEnumerateInstanceVersion pfn=
        (PFN_vkEnumerateInstanceVersion)
        vkGetInstanceProcAddr(VK_NULL_HANDLE,"vkEnumerateInstanceVersion");
    if (pfn) pfn(&loader_ver);
    uint32_t want = (loader_ver>=VK_MAKE_API_VERSION(0,1,4,0))
                    ? VK_MAKE_API_VERSION(0,1,4,0) : loader_ver;
    VkApplicationInfo ai={VK_STRUCTURE_TYPE_APPLICATION_INFO,NULL,
                          "vkscene3d",0,"vkscene3d",0,want};
    VkInstanceCreateInfo ici={VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
                              NULL,0,&ai,0,NULL,0,NULL};
    VkInstance inst; chk(vkCreateInstance(&ici,NULL,&inst),"vkCreateInstance");

    uint32_t npd=0; chk(vkEnumeratePhysicalDevices(inst,&npd,NULL),"enum phys");
    if(!npd){printf("FAIL: no physical devices\n");return 1;}
    VkPhysicalDevice pds[16]; if(npd>16)npd=16;
    chk(vkEnumeratePhysicalDevices(inst,&npd,pds),"enum phys2");
    VkPhysicalDevice pdev=VK_NULL_HANDLE;
    int want_venus = strstr(dev_want,"venus")||strstr(dev_want,"LibreCore");
    int want_llvmpipe = strstr(dev_want,"llvmpipe")||strstr(dev_want,"lavapipe");
    for(uint32_t i=0;i<npd;i++){
        VkPhysicalDeviceProperties pp; vkGetPhysicalDeviceProperties(pds[i],&pp);
        printf("pd%u: %s api=%u.%u.%u\n",i,pp.deviceName,
               VK_VERSION_MAJOR(pp.apiVersion),
               VK_VERSION_MINOR(pp.apiVersion),
               VK_VERSION_PATCH(pp.apiVersion));
        int nm = strstr(pp.deviceName,"Venus")||strstr(pp.deviceName,"LibreCore");
        int ll = strstr(pp.deviceName,"llvmpipe")||strstr(pp.deviceName,"lavapipe");
        if (pdev==VK_NULL_HANDLE) pdev=pds[i];
        if (want_venus && nm) {pdev=pds[i];break;}
        if (want_llvmpipe && ll) {pdev=pds[i];break;}
    }
    if (pdev==VK_NULL_HANDLE){printf("FAIL: no usable device\n");return 1;}
    VkPhysicalDeviceProperties pdp; vkGetPhysicalDeviceProperties(pdev,&pdp);
    printf("using device: %s\n",pdp.deviceName);

    /* ---- geometry ------------------------------------------------ */
    vcap=MAX_VERTS; verts=malloc(sizeof(Vert)*vcap); nv=0; nobj=0;
    /* object model matrices (T * Ry [* Rx]) — local coords, world via model */
    mat4 mm,cube_m,pyr_m,oct_m;
    mat4 lp_m,rp_m,lc_m,rc_m,lm_m,rm_m;
    m4_translate(mm,-0.95f,0.65f,0.25f);
    { mat4 r; m4_rotY(r,28.0f*M_PI/180.0f); m4_mul(mm,r,cube_m); }
    m4_translate(mm, 1.15f,0.0f,-0.35f);
    { mat4 r; m4_rotY(r,-18.0f*M_PI/180.0f); m4_mul(mm,r,pyr_m); }
    m4_translate(mm, 0.10f,1.75f,-1.10f);
    { mat4 ry,rx,r; m4_rotY(ry,35.0f*M_PI/180.0f); m4_rotX(rx,20.0f*M_PI/180.0f);
      m4_mul(ry,rx,r); m4_mul(mm,r,oct_m); }
    /* wing pillars + outer monoliths are translate-only groups */
    m4_translate(lp_m,-3.8f,0.0f,-1.2f);
    m4_translate(rp_m, 3.8f,0.0f,-1.2f);
    m4_translate(lm_m,-6.8f,0.0f,-3.5f);
    m4_translate(rm_m, 6.8f,0.0f,-3.5f);
    /* wing-top crystals: T * Ry * Rx */
    m4_translate(mm,-3.8f,3.35f,-1.2f);
    { mat4 ry,rx,r; m4_rotY(ry,30.0f*M_PI/180.0f); m4_rotX(rx,14.0f*M_PI/180.0f);
      m4_mul(ry,rx,r); m4_mul(mm,r,lc_m); }
    m4_translate(mm, 3.8f,3.35f,-1.2f);
    { mat4 ry,rx,r; m4_rotY(ry,-24.0f*M_PI/180.0f); m4_rotX(rx,-10.0f*M_PI/180.0f);
      m4_mul(ry,rx,r); m4_mul(mm,r,rc_m); }

    /* ground first: wide checkerboard terrace x[-14,14] z[-14,10] */
    { static const float gi[3]={0,-1,0}; float gc[3]={0.80f,0.82f,0.85f};
      float a[3]={-14,0,-14},b[3]={14,0,-14},c[3]={14,0,10},d[3]={-14,0,10};
      objs[nobj].first=nv; m4_ident(objs[nobj].model); nobj++;
      emit_quad(a,b,c,d,gi,gc,1); obj_end(); }
    /* hero cube: amber/orange, 6 distinct face albedos */
    { static const float cl[6][3]={
        {0.72f,0.30f,0.18f},{0.90f,0.45f,0.32f},{0.95f,0.62f,0.18f},
        {0.85f,0.68f,0.28f},{0.58f,0.26f,0.16f},{0.95f,0.58f,0.42f}};
      objs[nobj].first=nv; memcpy(objs[nobj].model,cube_m,64); nobj++;
      emit_box_local(0,0,0,1.3f,1.3f,1.3f,cl);
      obj_end(); }
    /* hero pyramid: blue/teal */
    { static const float pl[4][3]={
        {0.20f,0.35f,0.75f},{0.15f,0.60f,0.60f},
        {0.30f,0.75f,0.80f},{0.25f,0.50f,0.85f}};
      objs[nobj].first=nv; memcpy(objs[nobj].model,pyr_m,64); nobj++;
      emit_pyramid_local(0.65f,1.55f,pl);
      obj_end(); }
    /* hero floating octahedron: ruby */
    { static const float ol[8][3]={
        {0.72f,0.16f,0.24f},{0.85f,0.28f,0.36f},{0.62f,0.10f,0.20f},{0.92f,0.38f,0.30f},
        {0.68f,0.20f,0.30f},{0.88f,0.32f,0.42f},{0.58f,0.12f,0.22f},{0.95f,0.45f,0.38f}};
      objs[nobj].first=nv; memcpy(objs[nobj].model,oct_m,64); nobj++;
      emit_octa_local(0.55f,ol);
      obj_end(); }
    /* left wing: plinth + tall slate shaft pillar */
    { static const float plinth[3]={0.30f,0.32f,0.38f};
      static const float shaft[3]={0.46f,0.48f,0.56f};
      objs[nobj].first=nv; memcpy(objs[nobj].model,lp_m,64); nobj++;
      emit_box_solid(0,0.15f,0, 1.0f,0.3f,1.0f, plinth);
      emit_box_solid(0,1.60f,0, 0.6f,2.6f,0.6f, shaft);
      obj_end(); }
    /* left crystal: emerald octahedron */
    { static const float ec[8][3]={
        {0.10f,0.70f,0.40f},{0.18f,0.85f,0.50f},{0.06f,0.55f,0.32f},{0.24f,0.90f,0.60f},
        {0.12f,0.78f,0.45f},{0.20f,0.88f,0.55f},{0.08f,0.62f,0.35f},{0.28f,0.92f,0.65f}};
      objs[nobj].first=nv; memcpy(objs[nobj].model,lc_m,64); nobj++;
      emit_octa_local(0.50f,ec);
      obj_end(); }
    /* right wing: plinth + tall slate shaft pillar */
    { static const float plinth[3]={0.30f,0.32f,0.38f};
      static const float shaft[3]={0.46f,0.48f,0.56f};
      objs[nobj].first=nv; memcpy(objs[nobj].model,rp_m,64); nobj++;
      emit_box_solid(0,0.15f,0, 1.0f,0.3f,1.0f, plinth);
      emit_box_solid(0,1.60f,0, 0.6f,2.6f,0.6f, shaft);
      obj_end(); }
    /* right crystal: violet/magenta octahedron */
    { static const float vc[8][3]={
        {0.55f,0.15f,0.55f},{0.70f,0.28f,0.72f},{0.42f,0.10f,0.45f},{0.82f,0.40f,0.80f},
        {0.60f,0.20f,0.62f},{0.75f,0.34f,0.78f},{0.48f,0.14f,0.52f},{0.88f,0.48f,0.86f}};
      objs[nobj].first=nv; memcpy(objs[nobj].model,rc_m,64); nobj++;
      emit_octa_local(0.50f,vc);
      obj_end(); }
    /* outer ultrawide accents: stepped monoliths (2 shrinking tiers) */
    { static const float m0[3]={0.36f,0.38f,0.44f};
      static const float m1[3]={0.44f,0.40f,0.48f};
      objs[nobj].first=nv; memcpy(objs[nobj].model,lm_m,64); nobj++;
      emit_box_solid(0,0.40f,0, 1.5f,0.8f,1.5f, m0);  /* y 0.0..0.8  */
      emit_box_solid(0,1.15f,0, 0.9f,0.7f,0.9f,  m1);  /* y 0.8..1.5  */
      obj_end(); }
    { static const float m0[3]={0.36f,0.38f,0.44f};
      static const float m1[3]={0.44f,0.40f,0.48f};
      objs[nobj].first=nv; memcpy(objs[nobj].model,rm_m,64); nobj++;
      emit_box_solid(0,0.40f,0, 1.5f,0.8f,1.5f, m0);
      emit_box_solid(0,1.15f,0, 0.9f,0.7f,0.9f,  m1);
      obj_end(); }
    printf("geometry: %d verts, %d objects\n",nv,nobj);

    /* ---- memory type + device ------------------------------------ */
    VkPhysicalDeviceMemoryProperties mp;
    vkGetPhysicalDeviceMemoryProperties(pdev,&mp);
    uint32_t mt_host=UINT32_MAX;
    for(uint32_t t=0;t<mp.memoryTypeCount;t++){
        VkFlags fl=mp.memoryTypes[t].propertyFlags;
        if((fl&VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT)&&
           (fl&VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)&&mt_host==UINT32_MAX)
            mt_host=t;
    }
    if(mt_host==UINT32_MAX)mt_host=0;

    float prio=1.0f;
    VkDeviceQueueCreateInfo qci={VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        NULL,0,0,1,&prio};
    VkPhysicalDeviceFeatures feat={0};
    VkDeviceCreateInfo dci={VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,NULL,0,1,&qci,
                            0,NULL,0,NULL,&feat};
    VkDevice dev; chk(vkCreateDevice(pdev,&dci,NULL,&dev),"vkCreateDevice");
    VkQueue q; vkGetDeviceQueue(dev,0,0,&q);

    /* ---- images: color + depth ----------------------------------- */
    VkImage cimg,dimg; VkImageView cview,dview;
    VkImageCreateInfo cii={VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,NULL,0,
        VK_IMAGE_TYPE_2D,VK_FORMAT_R8G8B8A8_UNORM,{RW,RH,1},1,1,
        VK_SAMPLE_COUNT_1_BIT,VK_IMAGE_TILING_OPTIMAL,
        VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT|VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
        VK_SHARING_MODE_EXCLUSIVE,0,NULL,VK_IMAGE_LAYOUT_UNDEFINED};
    chk(vkCreateImage(dev,&cii,NULL,&cimg),"color image");
    VkMemoryRequirements mr; vkGetImageMemoryRequirements(dev,cimg,&mr);
    uint32_t mti=__builtin_ctz(mr.memoryTypeBits);
    VkDeviceMemory cmem;
    VkMemoryAllocateInfo mai={VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,NULL,
                              mr.size,mti};
    chk(vkAllocateMemory(dev,&mai,NULL,&cmem),"color mem");
    chk(vkBindImageMemory(dev,cimg,cmem,0),"color bind");
    VkImageViewCreateInfo cvi={VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,NULL,0,
        cimg,VK_IMAGE_VIEW_TYPE_2D,VK_FORMAT_R8G8B8A8_UNORM,
        {VK_COMPONENT_SWIZZLE_IDENTITY,VK_COMPONENT_SWIZZLE_IDENTITY,
         VK_COMPONENT_SWIZZLE_IDENTITY,VK_COMPONENT_SWIZZLE_IDENTITY},
        {VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1}};
    chk(vkCreateImageView(dev,&cvi,NULL,&cview),"color view");

    VkImageCreateInfo dii=cii;
    dii.format=VK_FORMAT_D32_SFLOAT;
    dii.usage=VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT;
    chk(vkCreateImage(dev,&dii,NULL,&dimg),"depth image");
    vkGetImageMemoryRequirements(dev,dimg,&mr);
    mti=__builtin_ctz(mr.memoryTypeBits);
    VkDeviceMemory dmem;
    mai.allocationSize=mr.size; mai.memoryTypeIndex=mti;
    chk(vkAllocateMemory(dev,&mai,NULL,&dmem),"depth mem");
    chk(vkBindImageMemory(dev,dimg,dmem,0),"depth bind");
    VkImageViewCreateInfo dvi=cvi;
    dvi.image=dimg; dvi.format=VK_FORMAT_D32_SFLOAT;
    dvi.subresourceRange.aspectMask=VK_IMAGE_ASPECT_DEPTH_BIT;
    chk(vkCreateImageView(dev,&dvi,NULL,&dview),"depth view");

    /* ---- render pass: color + depth ------------------------------ */
    VkAttachmentDescription atts[2]={
        {0,VK_FORMAT_R8G8B8A8_UNORM,VK_SAMPLE_COUNT_1_BIT,
         VK_ATTACHMENT_LOAD_OP_CLEAR,VK_ATTACHMENT_STORE_OP_STORE,
         VK_ATTACHMENT_LOAD_OP_DONT_CARE,VK_ATTACHMENT_STORE_OP_DONT_CARE,
         VK_IMAGE_LAYOUT_UNDEFINED,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL},
        {0,VK_FORMAT_D32_SFLOAT,VK_SAMPLE_COUNT_1_BIT,
         VK_ATTACHMENT_LOAD_OP_CLEAR,VK_ATTACHMENT_STORE_OP_DONT_CARE,
         VK_ATTACHMENT_LOAD_OP_DONT_CARE,VK_ATTACHMENT_STORE_OP_DONT_CARE,
         VK_IMAGE_LAYOUT_UNDEFINED,VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL}};
    VkAttachmentReference cref={0,VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
    VkAttachmentReference dref={1,VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL};
    VkSubpassDescription sp={0,VK_PIPELINE_BIND_POINT_GRAPHICS,0,NULL,1,&cref,
                             NULL,&dref,0,NULL};
    VkRenderPassCreateInfo rpci={VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,NULL,0,
                                 2,atts,1,&sp,0,NULL};
    VkRenderPass rp; chk(vkCreateRenderPass(dev,&rpci,NULL,&rp),"render pass");
    VkImageView views[2]={cview,dview};
    VkFramebufferCreateInfo fbci={VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,NULL,0,
        rp,2,views,RW,RH,1};
    VkFramebuffer fbh; chk(vkCreateFramebuffer(dev,&fbci,NULL,&fbh),"framebuffer");

    /* ---- pipeline layout: push constants {mvp,model} = 128 B ----- */
    VkPushConstantRange pcr={VK_SHADER_STAGE_VERTEX_BIT,0,128};
    VkPipelineLayoutCreateInfo plci={VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
        NULL,0,0,NULL,1,&pcr};
    VkPipelineLayout playout;
    chk(vkCreatePipelineLayout(dev,&plci,NULL,&playout),"playout");

    VkShaderModuleCreateInfo smci={VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        NULL,0,(size_t)vs_n,vs};
    VkShaderModule vsm; chk(vkCreateShaderModule(dev,&smci,NULL,&vsm),"vs module");
    smci.codeSize=(size_t)fs_n; smci.pCode=fs;
    VkShaderModule fsm; chk(vkCreateShaderModule(dev,&smci,NULL,&fsm),"fs module");

    /* ---- vertex input: pos,nrm,col (R32G32B32) + uv (R32G32), 44 B */
    VkVertexInputBindingDescription vb={0,sizeof(Vert),VK_VERTEX_INPUT_RATE_VERTEX};
    VkVertexInputAttributeDescription va[4]= {
        {0,0,VK_FORMAT_R32G32B32_SFLOAT,0},
        {1,0,VK_FORMAT_R32G32B32_SFLOAT,12},
        {2,0,VK_FORMAT_R32G32B32_SFLOAT,24},
        {3,0,VK_FORMAT_R32G32_SFLOAT,36}};
    VkPipelineVertexInputStateCreateInfo vin={
        VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,NULL,0,1,&vb,4,va};
    VkPipelineInputAssemblyStateCreateInfo ia={
        VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,NULL,0,
        VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,VK_FALSE};
    VkPipelineViewportStateCreateInfo vps={
        VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,NULL,0,1,NULL,1,NULL};
    VkPipelineRasterizationStateCreateInfo rast={
        VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,NULL,0,
        VK_FALSE,VK_FALSE,VK_POLYGON_MODE_FILL,VK_CULL_MODE_BACK_BIT,
        VK_FRONT_FACE_COUNTER_CLOCKWISE,VK_FALSE,0,0,0,1};
    VkPipelineMultisampleStateCreateInfo msaa={
        VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,NULL,0,
        VK_SAMPLE_COUNT_1_BIT,VK_FALSE,0,NULL,VK_FALSE,VK_FALSE};
    VkPipelineDepthStencilStateCreateInfo dss;
    memset(&dss,0,sizeof dss);
    dss.sType=VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO;
    dss.depthTestEnable=VK_TRUE; dss.depthWriteEnable=VK_TRUE;
    dss.depthCompareOp=VK_COMPARE_OP_LESS;
    dss.minDepthBounds=0.0f; dss.maxDepthBounds=1.0f;
    VkPipelineColorBlendAttachmentState cba={
        VK_FALSE,VK_BLEND_FACTOR_ONE,VK_BLEND_FACTOR_ZERO,VK_BLEND_OP_ADD,
        VK_BLEND_FACTOR_ONE,VK_BLEND_FACTOR_ZERO,VK_BLEND_OP_ADD,0xF};
    VkPipelineColorBlendStateCreateInfo cbst={
        VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,NULL,0,
        VK_FALSE,VK_LOGIC_OP_COPY,1,&cba,{0,0,0,0}};
    VkDynamicState dyn[2]={VK_DYNAMIC_STATE_VIEWPORT,VK_DYNAMIC_STATE_SCISSOR};
    VkPipelineDynamicStateCreateInfo dyns={
        VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,NULL,0,2,dyn};

    VkPipelineShaderStageCreateInfo stages[2]= {
        {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,NULL,0,
         VK_SHADER_STAGE_VERTEX_BIT,vsm,"main",NULL},
        {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,NULL,0,
         VK_SHADER_STAGE_FRAGMENT_BIT,fsm,"main",NULL}};
    VkGraphicsPipelineCreateInfo gpci={
        VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,NULL,0,2,stages,
        &vin,&ia,NULL,&vps,&rast,&msaa,&dss,&cbst,&dyns,
        playout,rp,0,VK_NULL_HANDLE,-1};
    VkPipeline pipe;
    chk(vkCreateGraphicsPipelines(dev,VK_NULL_HANDLE,1,&gpci,NULL,&pipe),
        "graphics pipeline");

    /* ---- vertex buffer ------------------------------------------- */
    VkBuffer vbuf,rbuf; VkDeviceMemory vmem,rmem;
    VkBufferCreateInfo vbi={VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,NULL,0,
        (VkDeviceSize)(nv*sizeof(Vert)),
        VK_BUFFER_USAGE_VERTEX_BUFFER_BIT,VK_SHARING_MODE_EXCLUSIVE,0,NULL};
    chk(vkCreateBuffer(dev,&vbi,NULL,&vbuf),"vbuf");
    vkGetBufferMemoryRequirements(dev,vbuf,&mr);
    mti=(mr.memoryTypeBits&(1u<<mt_host))?mt_host:__builtin_ctz(mr.memoryTypeBits);
    mai.allocationSize=mr.size; mai.memoryTypeIndex=mti;
    chk(vkAllocateMemory(dev,&mai,NULL,&vmem),"vmem");
    chk(vkBindBufferMemory(dev,vbuf,vmem,0),"vbind");
    void *vp; chk(vkMapMemory(dev,vmem,0,vbi.size,0,&vp),"vmap");
    memcpy(vp,verts,vbi.size); vkUnmapMemory(dev,vmem);

    VkDeviceSize rbsize=(VkDeviceSize)RW*RH*4;
    VkBufferCreateInfo rbi={VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,NULL,0,
        rbsize,VK_BUFFER_USAGE_TRANSFER_DST_BIT,VK_SHARING_MODE_EXCLUSIVE,0,NULL};
    chk(vkCreateBuffer(dev,&rbi,NULL,&rbuf),"rbuf");
    vkGetBufferMemoryRequirements(dev,rbuf,&mr);
    mti=(mr.memoryTypeBits&(1u<<mt_host))?mt_host:__builtin_ctz(mr.memoryTypeBits);
    mai.allocationSize=mr.size; mai.memoryTypeIndex=mti;
    chk(vkAllocateMemory(dev,&mai,NULL,&rmem),"rmem");
    chk(vkBindBufferMemory(dev,rbuf,rmem,0),"rbind");

    /* ---- camera: eye(0.6,2.7,8.5) -> courtyard centre, up +Y ---- */
    /* wide-enough FOV to frame hero cluster + x=+-3.8 pillars + x=+-6.8
     * monoliths across 16:9 (1920x1080) and 21:9 (2560x1080). */
    float eye[3]={0.6f,2.7f,8.5f}, tgt[3]={0.0f,0.8f,-2.0f}, up[3]={0,1,0};
    mat4 V,P,mvp;
    m4_lookat(V,eye,tgt,up);
    m4_persp(P,52.0f*M_PI/180.0f,(float)RW/(float)RH,0.1f,60.0f);
    m4_mul(P,V,mvp);

    /* ---- command buffer ------------------------------------------ */
    VkCommandPoolCreateInfo cpci={VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
        NULL,0,0};
    VkCommandPool cpool; chk(vkCreateCommandPool(dev,&cpci,NULL,&cpool),"cmdpool");
    VkCommandBufferAllocateInfo cbai={VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        NULL,cpool,VK_COMMAND_BUFFER_LEVEL_PRIMARY,1};
    VkCommandBuffer cb; chk(vkAllocateCommandBuffers(dev,&cbai,&cb),"cmdbuf");
    VkCommandBufferBeginInfo bbi={VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
        NULL,VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,NULL};
    chk(vkBeginCommandBuffer(cb,&bbi),"begin cb");

    VkClearValue clears[2]={{{{0.45f,0.68f,0.92f,1.0f}}},{{{1.0f}}}};
    VkRenderPassBeginInfo rpb={VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,NULL,
        rp,fbh,{{0,0},{RW,RH}},2,clears};
    vkCmdBeginRenderPass(cb,&rpb,VK_SUBPASS_CONTENTS_INLINE);
    vkCmdBindPipeline(cb,VK_PIPELINE_BIND_POINT_GRAPHICS,pipe);
    VkDeviceSize voff=0; vkCmdBindVertexBuffers(cb,0,1,&vbuf,&voff);
    VkViewport vport={0,0,(float)RW,(float)RH,0,1};
    vkCmdSetViewport(cb,0,1,&vport);
    VkRect2D sc={{0,0},{RW,RH}}; vkCmdSetScissor(cb,0,1,&sc);

    for (int i=0;i<nobj;i++) {
        mat4 omvp; m4_mul(mvp,objs[i].model,omvp);
        uint8_t pc[128];
        memcpy(pc,omvp,64); memcpy(pc+64,objs[i].model,64);
        vkCmdPushConstants(cb,playout,VK_SHADER_STAGE_VERTEX_BIT,0,128,pc);
        vkCmdDraw(cb,objs[i].count,1,objs[i].first,0);
    }
    vkCmdEndRenderPass(cb);

    VkBufferImageCopy bic={0,0,0,{VK_IMAGE_ASPECT_COLOR_BIT,0,0,1},
                            {0,0,0},{RW,RH,1}};
    vkCmdCopyImageToBuffer(cb,cimg,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                           rbuf,1,&bic);
    VkMemoryBarrier mb={VK_STRUCTURE_TYPE_MEMORY_BARRIER,NULL,
        VK_ACCESS_TRANSFER_WRITE_BIT,VK_ACCESS_HOST_READ_BIT};
    vkCmdPipelineBarrier(cb,VK_PIPELINE_STAGE_TRANSFER_BIT,
        VK_PIPELINE_STAGE_HOST_BIT,0,1,&mb,0,NULL,0,NULL);
    chk(vkEndCommandBuffer(cb),"end cb");

    VkFenceCreateInfo fci={VK_STRUCTURE_TYPE_FENCE_CREATE_INFO,NULL,0};
    VkFence fence; chk(vkCreateFence(dev,&fci,NULL,&fence),"fence");
    VkSubmitInfo si={VK_STRUCTURE_TYPE_SUBMIT_INFO,NULL,0,NULL,NULL,1,&cb,0,NULL};
    chk(vkQueueSubmit(q,1,&si,fence),"submit");
    chk(vkWaitForFences(dev,1,&fence,VK_TRUE,UINT64_MAX),"fence wait");

    /* ---- readback + SSAA box-filter downsample to W x H --------- */
    uint8_t *px; chk(vkMapMemory(dev,rmem,0,rbsize,0,(void**)&px),"rmap");
    /* final RGB image at the requested output size (top-down rows). */
    uint8_t *out=malloc((size_t)W*H*3);
    for(int y=0;y<H;y++) for(int x=0;x<W;x++){
        uint32_t sr=0,sg=0,sb=0;
        for(int dy=0;dy<SSAA;dy++) for(int dx=0;dx<SSAA;dx++){
            uint8_t *p=px+((size_t)(y*SSAA+dy)*RW + (x*SSAA+dx))*4;
            sr+=p[0]; sg+=p[1]; sb+=p[2];
        }
        uint32_t n=(uint32_t)(SSAA*SSAA);
        uint8_t *o=out+((size_t)y*W+x)*3;
        o[0]=(uint8_t)((sr+n/2)/n); o[1]=(uint8_t)((sg+n/2)/n);
        o[2]=(uint8_t)((sb+n/2)/n);
    }
    FILE *of=fopen(out_path,"wb");
    if(!of){perror(out_path);return 1;}
    fprintf(of,"P6\n%d %d\n255\n",W,H);
    fwrite(out,3,(size_t)W*H,of);
    fclose(of);

    /* ---- verification (on the downsampled W x H image) ---------- */
    int sky=0,lit=0,colorful=0;
    /* distinct RGB triples via a small open-address hash */
    #define HASHN (1<<20)
    static uint32_t seen[HASHN]; static int nseen;
    memset(seen,0,sizeof seen); nseen=0;
    for(int i=0;i<W*H;i++){
        uint8_t *p=out+(size_t)i*3;
        int r=p[0],g=p[1],b=p[2];
        int is_sky = abs(r-115)<=3 && abs(g-173)<=3 && abs(b-235)<=3;
        if(is_sky) sky++; else lit++;
        int mx=r>g?(r>b?r:b):(g>b?g:b), mn=r<g?(r<b?r:b):(g<b?g:b);
        if(!is_sky && (mx-mn)>30) colorful++;
        uint32_t key=((uint32_t)r<<16)|((uint32_t)g<<8)|b;
        uint32_t h=(key*2654435761u)&(HASHN-1);
        while(seen[h] && seen[h]!=key+1) h=(h+1)&(HASHN-1);
        if(!seen[h]){seen[h]=key+1;nseen++;}
    }
    free(out);
    vkUnmapMemory(dev,rmem);
    printf("stats: sky=%d lit=%d colorful=%d unique_rgb=%d total=%d\n",
           sky,lit,colorful,nseen,W*H);
    int ok = sky>0 && lit>(W*H/20) && nseen>100 && colorful>0;
    if(!ok){printf("FAIL: verification asserts\n");return 1;}
    printf("G6LC_VKSCENE3D_PASS device=\"%s\" api=%u.%u.%u size=%dx%d "
           "ssaa=%d out=%s sky=%d lit=%d colorful=%d unique_rgb=%d\n",
           pdp.deviceName,VK_VERSION_MAJOR(pdp.apiVersion),
           VK_VERSION_MINOR(pdp.apiVersion),VK_VERSION_PATCH(pdp.apiVersion),
           W,H,SSAA,out_path,sky,lit,colorful,nseen);
    return 0;
}
