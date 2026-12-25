// One isolated helper per session. Login data travels only through stdin.
// No credentials in argv, persistent bitmap cache or resource redirection.
#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <time.h>
#include <pthread.h>
#include <freerdp/graphics.h>
#include <freerdp/codec/color.h>
#include <freerdp/client/disp.h>
#include <freerdp/addin.h>
#include <freerdp/client.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/channels/channels.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/gdi/gfx.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <freerdp/freerdp.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/input.h>
#include <freerdp/error.h>
#include <freerdp/settings.h>
#include <winpr/synch.h>

static int output;
static char host[256];
static unsigned port;
static BOOL verified, active;
static BOOL readall(void *p, size_t n) {
    while (n) {
        ssize_t r = read(STDIN_FILENO, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return FALSE;
        p = (char *)p + r;
        n -= r;
    }
    return TRUE;
}
static BOOL emit(const void *p, size_t n) {
    while (n) {
        ssize_t r = write(output, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return FALSE;
        p = (const char *)p + r;
        n -= r;
    }
    return TRUE;
}
static BOOL header(char kind, uint32_t length) {
    BYTE b[5] = {kind, length >> 24, length >> 16, length >> 8, length};
    return emit(b, sizeof b);
}
static int verify(freerdp *f, const BYTE *pem, size_t n, const char *name, UINT16 p, DWORD flags) {
    // The parent evaluates the certificate for the originally requested host.
    // No implicit trust on a redirect, a changed endpoint, or a second TLS handshake.
    if (verified || !name || strcasecmp(host, name) || p != port || !n || n > 262144 ||
        (flags & (VERIFY_CERT_FLAG_GATEWAY | VERIFY_CERT_FLAG_REDIRECT | VERIFY_CERT_FLAG_HTTP))) return 0;
    BYTE reply = 0;
    if (!header('C', (uint32_t)n) || !emit(pem,n) || !readall(&reply,1) || reply != 1) return 0;
    verified = TRUE;
    return 2;
}
static BOOL valid_size(UINT32 w, UINT32 h) {
    return w && h && w <= 8192 && h <= 8192 && (uint64_t)w*h <= 16777216;
}
// Each slot holds a complete bitmap. Never modify a slot while Core Animation
// may still be using it. Only copy the union of changes since its last use.
enum { SLOT_COUNT=3, SLOT_BYTES=64*1024*1024 };
static BYTE *mapping;
typedef struct {
    int left, top, right, bottom;
    BOOL dirty, in_use;
} Surface;
static Surface slots[SLOT_COUNT];
static BOOL pending;
static uint64_t next_frame;
static unsigned surface_width, surface_height;

static BOOL map_surfaces(void) {
    // fd 2 is an inherited, unlinked POSIX shared memory object. Detach it
    // before any library logging and keep only the mapping.
    mapping=mmap(NULL,SLOT_COUNT*SLOT_BYTES,PROT_READ|PROT_WRITE,MAP_SHARED,STDERR_FILENO,0);
    if (mapping==MAP_FAILED) return FALSE;
    int sink=open("/dev/null",O_WRONLY);
    if (sink<0 || dup2(sink,STDERR_FILENO)<0) return FALSE;
    close(sink);
    return TRUE;
}
static void reset_surfaces(unsigned w,unsigned h) {
    surface_width=w;
    surface_height=h;
    for (int i=0;i<SLOT_COUNT;i++) {
        Surface *s=&slots[i];
        s->dirty=TRUE;
        s->left=s->top=0;
        s->right=w;
        s->bottom=h;
    }
    pending=FALSE;
}
// FreeRDP holds its update lock around paint callbacks on both the legacy
// and graphics-channel paths. Do not block those callbacks on a pipe write.
static BOOL paint(rdpContext *ctx) {
    rdpGdi *gdi=ctx->gdi;
    HGDI_RGN r=gdi->primary->hdc->hwnd->invalid;
    if (r->null) return TRUE;
    const int width=gdi->width,height=gdi->height;
    if (!valid_size(width,height)) return FALSE;
    if (width!=surface_width || height!=surface_height) reset_surfaces(width,height);
    int x=r->x,y=r->y,w=r->w,h=r->h;
    if (x<0 || y<0 || w<=0 || h<=0 || w>width-x || h>height-y) return FALSE;
    for (int i=0;i<SLOT_COUNT;i++) {
        Surface *s=&slots[i];
        if (!s->dirty || x<s->left) s->left=x;
        if (!s->dirty || y<s->top) s->top=y;
        if (!s->dirty || x+w>s->right) s->right=x+w;
        if (!s->dirty || y+h>s->bottom) s->bottom=y+h;
        s->dirty=TRUE;
    }
    pending=TRUE;
    return TRUE;
}
static BOOL publish(rdpContext *ctx) {
    const uint64_t now=clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (now<next_frame) return TRUE;
    uint16_t info[3];
    int slot=-1;
    rdp_update_lock(ctx->update);
    if (pending) {
        rdpGdi *gdi=ctx->gdi;
        if (!gdi || !gdi->primary_buffer || surface_width!=gdi->width ||
            surface_height!=gdi->height || gdi->stride<4*surface_width) {
            rdp_update_unlock(ctx->update);
            return FALSE;
        }
        for(int i=0;i<SLOT_COUNT;i++) {
            Surface *s=&slots[i];
            if (s->in_use) continue;
            const size_t stride=surface_width*4;
            const size_t width=(s->right-s->left)*4;
            BYTE *dst=mapping+(size_t)i*SLOT_BYTES;
            for(int row=s->top;row<s->bottom;row++)
                memcpy(dst+row*stride+4*s->left,
                       gdi->primary_buffer+(size_t)row*gdi->stride+4*s->left,width);
            info[0]=htons(i); info[1]=htons(surface_width); info[2]=htons(surface_height);
            s->dirty=FALSE;
            s->in_use=TRUE;
            pending=FALSE;
            slot=i;
            next_frame=now+16000000;
            break;
        }
    }
    rdp_update_unlock(ctx->update);
    return slot<0 || (header('M',sizeof info) && emit(info,sizeof info));
}
static BOOL resize(rdpContext *ctx) {
    UINT32 w=freerdp_settings_get_uint32(ctx->settings,FreeRDP_DesktopWidth);
    UINT32 h=freerdp_settings_get_uint32(ctx->settings,FreeRDP_DesktopHeight);
    if (!valid_size(w,h) || !gdi_resize(ctx->gdi,w,h)) return FALSE;
    reset_surfaces(w,h);
    return TRUE;
}
// Cache callbacks also run for previously seen pointer IDs. Only the event
// loop writes to stdout, so cursor and frame messages cannot interleave.
enum { CURSOR_MAX=384 };
static BYTE cursor[8+CURSOR_MAX*CURSOR_MAX*4];
static int cursor_length=-1;
static BOOL cursor_default(rdpContext *ctx) { cursor_length=0; return TRUE; }
static BOOL cursor_null(rdpContext *ctx) { cursor_length=1; return TRUE; }
static BOOL cursor_set(rdpContext *ctx,rdpPointer *ptr) {
    if (!ptr || !ptr->width || !ptr->height || ptr->width>CURSOR_MAX || ptr->height>CURSOR_MAX ||
        ptr->xPos>=ptr->width || ptr->yPos>=ptr->height || !ptr->xorMaskData ||
        !freerdp_image_copy_from_pointer_data(cursor+8,PIXEL_FORMAT_RGBA32,0,0,0,
            ptr->width,ptr->height,ptr->xorMaskData,ptr->lengthXorMask,ptr->andMaskData,
            ptr->lengthAndMask,ptr->xorBpp,&ctx->gdi->palette)) return cursor_default(ctx);
    uint16_t shape[]={htons(ptr->width),htons(ptr->height),htons(ptr->xPos),htons(ptr->yPos)};
    memcpy(cursor,shape,sizeof shape);
    cursor_length=8+ptr->width*ptr->height*4;
    return TRUE;
}
static BOOL publish_cursor(rdpContext *ctx) {
    rdp_update_lock(ctx->update);
    int length=cursor_length;
    cursor_length=-1;
    BYTE *pixels=length>1?malloc(length):NULL;
    if (pixels) memcpy(pixels,cursor,length);
    rdp_update_unlock(ctx->update);
    if (length<0) return TRUE;
    BYTE hidden=1;
    BOOL ok=(length<=1 || pixels) && header('P',length) &&
             (!length || emit(length==1?&hidden:pixels,length));
    free(pixels);
    return ok;
}

// Display Control is independent of H.264. Its callbacks run on the DVC worker.
static pthread_mutex_t display_lock=PTHREAD_MUTEX_INITIALIZER;
static DispClientContext *display;
static uint64_t max_area;
static BOOL announced;
static UINT display_caps(DispClientContext *d,UINT32 count,UINT32 a,UINT32 b) {
    pthread_mutex_lock(&display_lock);
    if (d==display) max_area=count?(uint64_t)a*b:0;
    pthread_mutex_unlock(&display_lock);
    return CHANNEL_RC_OK;
}
static BOOL display_status(void) {
    pthread_mutex_lock(&display_lock);
    BOOL available=display && max_area;
    pthread_mutex_unlock(&display_lock);
    if (available==announced) return TRUE;
    announced=available;
    return header(available?'D':'X',0);
}
static BOOL request_size(UINT32 w,UINT32 h,UINT32 scale) {
    if (!valid_size(w,h) || w<200 || h<200 || w%2 || (scale!=100 && scale!=200)) return FALSE;
    DISPLAY_CONTROL_MONITOR_LAYOUT layout={.Flags=DISPLAY_CONTROL_MONITOR_PRIMARY,
        .Width=w,.Height=h,.DesktopScaleFactor=scale,.DeviceScaleFactor=scale==200?180:100,
        .PhysicalWidth=w*2540/(96*scale),.PhysicalHeight=h*2540/(96*scale)};
    pthread_mutex_lock(&display_lock);
    BOOL sent=display && max_area>=(uint64_t)w*h && display->SendMonitorLayout &&
        display->SendMonitorLayout(display,1,&layout)==CHANNEL_RC_OK;
    pthread_mutex_unlock(&display_lock);
    return sent || header('F',0);
}
extern BOOL VCAPITYPE drdynvc_VirtualChannelEntryEx(PCHANNEL_ENTRY_POINTS_EX,PVOID);
static BOOL load_graphics(freerdp *f) {
    rdpContext *ctx=f->context;
    const char *args[]={RDPGFX_CHANNEL_NAME};
    const char *disp_args[]={DISP_CHANNEL_NAME};
    return freerdp_client_add_dynamic_channel(ctx->settings,1,disp_args) &&
        (!freerdp_settings_get_bool(ctx->settings,FreeRDP_SupportGraphicsPipeline) ||
            freerdp_client_add_dynamic_channel(ctx->settings,1,args)) &&
        freerdp_settings_set_bool(ctx->settings,FreeRDP_SupportDynamicChannels,TRUE) &&
        freerdp_channels_client_load_ex(ctx->channels,ctx->settings,
            drdynvc_VirtualChannelEntryEx,ctx->settings)==0;
}
static void channel_open(void *data,const ChannelConnectedEventArgs *e) {
    rdpContext *ctx=data;
    if (!strcmp(e->name,DISP_DVC_CHANNEL_NAME) && e->pInterface) {
        pthread_mutex_lock(&display_lock);
        display=e->pInterface;
        max_area=0;
        display->DisplayControlCaps=display_caps;
        pthread_mutex_unlock(&display_lock);
    }
    if (!strcmp(e->name,RDPGFX_DVC_CHANNEL_NAME) &&
        (!ctx->gdi || !e->pInterface || !gdi_graphics_pipeline_init(ctx->gdi,e->pInterface)))
        freerdp_abort_connect_context(ctx);
}
static void channel_close(void *data,const ChannelDisconnectedEventArgs *e) {
    rdpContext *ctx=data;
    if (!strcmp(e->name,DISP_DVC_CHANNEL_NAME)) {
        pthread_mutex_lock(&display_lock);
        display=NULL;
        max_area=0;
        pthread_mutex_unlock(&display_lock);
    }
    if (ctx->gdi && e->pInterface && !strcmp(e->name,RDPGFX_DVC_CHANNEL_NAME))
        gdi_graphics_pipeline_uninit(ctx->gdi,e->pInterface);
}
static BOOL connected(freerdp *f) {
    rdpContext *ctx=f->context;
    rdpSettings *s=ctx->settings;
    if (!verified || !freerdp_settings_get_bool(s,FreeRDP_NlaSecurity) ||
        !valid_size(freerdp_settings_get_uint32(s,FreeRDP_DesktopWidth),
                    freerdp_settings_get_uint32(s,FreeRDP_DesktopHeight)) ||
        !gdi_init(f,PIXEL_FORMAT_BGRX32)) return FALSE;
    reset_surfaces(ctx->gdi->width,ctx->gdi->height);
    ctx->update->EndPaint=paint;
    ctx->update->DesktopResize=resize;
    const rdpPointer prototype={.size=sizeof(rdpPointer),.Set=cursor_set,
        .SetNull=cursor_null,.SetDefault=cursor_default};
    graphics_register_pointer(ctx->graphics,&prototype);
    active=TRUE;
    return header('R',0);
}
static void disconnected(freerdp *f) {
    if (f->context->gdi) gdi_free(f);
}
static BOOL configure(rdpSettings *s) {
    uint16_t words[8];
    if (!readall(words,sizeof words)) return FALSE;
    for (int i=0;i<8;i++) words[i]=ntohs(words[i]);
    port=words[0];
    char user[1025]={0}, domain[1025]={0}, password[4097]={0};
    if (!port || !valid_size(words[1],words[2]) || !words[3] || !words[4] || !words[6] ||
        words[3]>=sizeof host || words[4]>=sizeof user || words[5]>=sizeof domain ||
        words[6]>=sizeof password || !readall(host,words[3]) || !readall(user,words[4]) ||
        !readall(domain,words[5]) || !readall(password,words[6])) return FALSE;
    BOOL ok=freerdp_settings_set_string(s,FreeRDP_Password,password);
    memset_s(password,sizeof password,0,sizeof password);
#define S(k,v) freerdp_settings_set_string(s,FreeRDP_##k,v)
#define U(k,v) freerdp_settings_set_uint32(s,FreeRDP_##k,v)
#define B(k,v) freerdp_settings_set_bool(s,FreeRDP_##k,v)
    UINT32 scale=(words[7]&2)?200:100;
    return ok && B(SupportDisplayControl,TRUE) && B(DynamicResolutionUpdate,TRUE) &&
        U(DesktopScaleFactor,scale) && U(DeviceScaleFactor,scale==200?180:100) &&
        U(DesktopPhysicalWidth,words[1]*2540/(96*scale)) &&
        U(DesktopPhysicalHeight,words[2]*2540/(96*scale)) && S(ServerHostname,host) && U(ServerPort,port) && S(Username,user) &&
        (!*domain || S(Domain,domain)) && U(DesktopWidth,words[1]) && U(DesktopHeight,words[2]) &&
        U(ColorDepth,32) && U(TcpConnectTimeout,10000) && B(ExternalCertificateManagement,TRUE) &&
        B(Authentication,TRUE) && B(NlaSecurity,TRUE) && B(RdpSecurity,FALSE) && B(TlsSecurity,FALSE) &&
        B(ExtSecurity,FALSE) && B(AadSecurity,FALSE) && B(RdstlsSecurity,FALSE) &&
        freerdp_settings_set_uint16(s,FreeRDP_TLSMinVersion,0x0303) &&
        B(SoftwareGdi,TRUE) && B(AllowFontSmoothing,TRUE) && B(DesktopResize,TRUE) &&
        U(ConnectionType,7) && B(FastPathOutput,TRUE) && B(FastPathInput,TRUE) &&
        B(FrameMarkerCommandEnabled,TRUE) && B(GfxH264,(words[7]&1)!=0) &&
        B(GfxAVC444,(words[7]&1)!=0) && B(GfxAVC444v2,(words[7]&1)!=0) &&
        B(SupportGraphicsPipeline,(words[7]&1)!=0) && B(RedirectClipboard,FALSE) && B(DeviceRedirection,FALSE) &&
        B(AudioCapture,FALSE) && B(AudioPlayback,FALSE) && B(AutoReconnectionEnabled,FALSE) &&
        B(BitmapCachePersistEnabled,FALSE) && B(NetworkAutoDetect,FALSE) && B(CompressionEnabled,TRUE);
}
static BOOL inputs(rdpContext *ctx) {
    struct pollfd fd={STDIN_FILENO,POLLIN,0};
    for (int i=0;i<128 && poll(&fd,1,0)>0;i++) {
        uint16_t b[4];
        if (!readall(b,sizeof b)) return FALSE;
        for (int j=0;j<4;j++) b[j]=ntohs(b[j]);
        if (b[0]==1) {
            if (!freerdp_input_send_mouse_event(ctx->input,b[1],b[2],b[3])) return FALSE;
        } else if (b[0]==2) {
            if (!freerdp_input_send_keyboard_event_ex(ctx->input,b[1]!=0,b[1]==2,b[2])) return FALSE;
        } else if (b[0]==4) {
            if (!request_size(b[1],b[2],b[3])) return FALSE;
        } else if (b[0]==3 && b[1]<SLOT_COUNT && slots[b[1]].in_use) {
            slots[b[1]].in_use=FALSE;
        } else return FALSE;
    }
    return TRUE;
}
static BYTE reason(UINT32 error) {
    switch(error) {
    case FREERDP_ERROR_AUTHENTICATION_FAILED:
    case FREERDP_ERROR_CONNECT_LOGON_FAILURE:
    case FREERDP_ERROR_CONNECT_WRONG_PASSWORD:
    case FREERDP_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS: return 1;
    case FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT:
    case FREERDP_ERROR_CONNECT_ACCOUNT_DISABLED:
    case FREERDP_ERROR_CONNECT_LOGON_TYPE_NOT_GRANTED:
    case FREERDP_ERROR_CONNECT_ACCESS_DENIED:
    case FREERDP_ERROR_CONNECT_ACCOUNT_RESTRICTION: return 2;
    case FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED:
    case FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE: return 3;
    case FREERDP_ERROR_TLS_CONNECT_FAILED:
    case FREERDP_ERROR_SECURITY_NEGO_CONNECT_FAILED: return 4;
    case FREERDP_ERROR_DNS_ERROR:
    case FREERDP_ERROR_DNS_NAME_NOT_FOUND: return 5;
    default: return 6;
    }
}
int main(void) {
    if (!map_surfaces()) return 2;
    output=dup(STDOUT_FILENO);
    if (output<0 || dup2(STDERR_FILENO,STDOUT_FILENO)<0) return 2;
    signal(SIGPIPE,SIG_IGN);
    freerdp *f=freerdp_new();
    if (!f || !freerdp_context_new(f)) return 2;
    rdpContext *ctx=f->context;
    f->VerifyX509Certificate=verify;
    f->PostConnect=connected;
    f->PostDisconnect=disconnected;
    if (!configure(ctx->settings)) return 2;
    {
        if (freerdp_register_addin_provider(freerdp_channels_load_static_addin_entry,0)!=CHANNEL_RC_OK ||
            PubSub_SubscribeChannelConnected(ctx->pubSub,channel_open)<0 ||
            PubSub_SubscribeChannelDisconnected(ctx->pubSub,channel_close)<0) return 2;
        f->LoadChannels=load_graphics;
    }
    if (freerdp_connect(f)) {
        while (!freerdp_shall_disconnect_context(ctx)) {
            HANDLE handles[64];
            DWORD n=freerdp_get_event_handles(ctx,handles,64);
            if (!n || n>64 || !inputs(ctx) || !display_status() || !publish_cursor(ctx) || !publish(ctx)) break;
            DWORD result=WaitForMultipleObjects(n,handles,FALSE,4);
            if (result==WAIT_FAILED || (result!=WAIT_TIMEOUT && !freerdp_check_event_handles(ctx))) break;
        }
    }
    BYTE code=active?0:reason(freerdp_get_last_error(ctx));
    if (header('E',1)) emit(&code,1);
    freerdp_disconnect(f);
    freerdp_context_free(f);
    freerdp_free(f);
    return active?0:1;
}
