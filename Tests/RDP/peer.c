// A single synthetic NLA session, bound only to loopback. No OS input or screen access.
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>
#include <signal.h>
#include <stdio.h>
#include <freerdp/freerdp.h>
#include <freerdp/peer.h>
#include <freerdp/crypto/certificate.h>
#include <freerdp/crypto/privatekey.h>
#include <freerdp/settings.h>
#include <winpr/synch.h>
#include <winpr/ssl.h>
#include <freerdp/server/rdpgfx.h>
#include <freerdp/channels/wtsvc.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/drdynvc.h>
#include <winpr/wtsapi.h>
static BOOL gfx_test,activated;
static UINT advertise(RdpgfxServerContext *gfx, const RDPGFX_CAPS_ADVERTISE_PDU *caps) {
    RDPGFX_CAPS_CONFIRM_PDU selected={0};
    for (unsigned i=0;i<caps->capsSetCount;i++) {
        RDPGFX_CAPSET *set=&caps->capsSets[i];
        if (set->version==RDPGFX_CAPVERSION_81) selected.capsSet=set;
    }
    if (!selected.capsSet) return ERROR_NOT_SUPPORTED;
    printf("RDPGFX 8.1, AVC420 advertised %d\n",!!(selected.capsSet->flags & RDPGFX_CAPS_FLAG_AVC420_ENABLED));
    MONITOR_DEF monitor={.right=3839,.bottom=2159,.flags=1};
    RDPGFX_RESET_GRAPHICS_PDU reset={.width=3840,.height=2160,.monitorCount=1,.monitorDefArray=&monitor};
    RDPGFX_CREATE_SURFACE_PDU surface={.surfaceId=1,.width=3840,.height=2160,.pixelFormat=GFX_PIXEL_FORMAT_XRGB_8888};
    RDPGFX_MAP_SURFACE_TO_OUTPUT_PDU map={.surfaceId=1};
    RECTANGLE_16 rect={.left=0,.top=0,.right=128,.bottom=64};
    RDPGFX_SOLID_FILL_PDU fill={.surfaceId=1,.fillPixel={.B=200,.G=100,.R=20,.XA=255},.fillRectCount=1,.fillRects=&rect};
    RDPGFX_START_FRAME_PDU start={.frameId=1};
    RDPGFX_END_FRAME_PDU end={.frameId=1};
    if(gfx->CapsConfirm(gfx,&selected) || gfx->ResetGraphics(gfx,&reset) ||
       gfx->CreateSurface(gfx,&surface) || gfx->MapSurfaceToOutput(gfx,&map) ||
       gfx->StartFrame(gfx,&start) || gfx->SolidFill(gfx,&fill) || gfx->EndFrame(gfx,&end))
        return ERROR_INTERNAL_ERROR;
    puts("GFX frame sent");
    return CHANNEL_RC_OK;
}
static BOOL ready(freerdp_peer *peer) {return TRUE;}
static BOOL paint(freerdp_peer *peer) {
    rdpContext *ctx=peer->context;
    unsigned w=freerdp_settings_get_uint32(ctx->settings,FreeRDP_DesktopWidth);
    unsigned h=freerdp_settings_get_uint32(ctx->settings,FreeRDP_DesktopHeight);
    if (!w || w>3840 || !h || h>2160) return FALSE;
    printf("desktop %u x %u\n",w,h);
    // Repeated 1536 x 896 desktop region in 64 x 32 tiles. The final tile
    // carries a sequence number so the client can check the last update.
    if (getenv("YC_SCROLL_TEST")) {
        if (w<1536 || h<896) return FALSE;
        BYTE tile[64*32*4];
        memset(tile,0xff,sizeof tile);
        for (int frame=1;frame<=60;frame++) {
            for(unsigned y=0;y<896;y+=32) for(unsigned x=0;x<1536;x+=64) {
                for(unsigned i=0;i<64*32;i++) {
                    tile[4*i]=frame;
                    tile[4*i+1]=(x+i+frame*7)%256;
                    tile[4*i+2]=(y+frame*3+i/64)%256;
                }
                BITMAP_DATA rect={.destLeft=x,.destTop=y,.destRight=x+63,.destBottom=y+31,
                    .width=64,.height=32,.bitsPerPixel=32,.bitmapLength=sizeof tile,.bitmapDataStream=tile};
                BITMAP_UPDATE update={.number=1,.rectangles=&rect,.skipCompression=TRUE};
                if(!ctx->update->BitmapUpdate(ctx,&update)) return FALSE;
            }
        }
        puts("scroll complete");
        return TRUE;
    }
    if (gfx_test) { activated=TRUE; return TRUE; }
    BYTE pixels[64*32*4];
    for(unsigned y=0;y<64;y+=32) for(unsigned x=0;x<128;x+=64) {
        for(unsigned i=0;i<64*32;i++) {
            pixels[4*i]=200;
            pixels[4*i+1]=y+100;
            pixels[4*i+2]=x+20;
            pixels[4*i+3]=255;
        }
        BITMAP_DATA rect={.destLeft=x,.destTop=y,.destRight=x+63,.destBottom=y+31,
            .width=64,.height=32,.bitsPerPixel=32,.bitmapLength=sizeof pixels,.bitmapDataStream=pixels};
        BITMAP_UPDATE update={.number=1,.rectangles=&rect,.skipCompression=TRUE};
        if(!ctx->update->BitmapUpdate(ctx,&update)) return FALSE;
    }
    return TRUE;
}
static BOOL mouse(rdpInput *input,UINT16 flags,UINT16 x,UINT16 y) {
    puts("mouse"); return TRUE;
}
static BOOL key(rdpInput *input,UINT16 flags,UINT8 code) {
    puts("keyboard"); return TRUE;
}
int main(int argc, char **argv) {
    if(argc!=4) return 2;
    setbuf(stdout,NULL);
    alarm(150);
    signal(SIGPIPE,SIG_IGN);
    if(!winpr_InitializeSSL(WINPR_SSL_INIT_DEFAULT)) return 8;
    int fd=socket(AF_INET,SOCK_STREAM,0),yes=1;
    struct sockaddr_in local={.sin_family=AF_INET,.sin_port=htons(49583),.sin_addr.s_addr=htonl(INADDR_LOOPBACK)};
    setsockopt(fd,SOL_SOCKET,SO_REUSEADDR,&yes,sizeof yes);
    if(bind(fd,(struct sockaddr*)&local,sizeof local)||listen(fd,1)) return 3;
    puts("ready");
    int remote=accept(fd,NULL,NULL);
    close(fd);
    if(remote<0) return 4;
    gfx_test=getenv("YC_GFX_TEST")!=NULL;
    if (gfx_test && !WTSRegisterWtsApiFunctionTable(FreeRDP_InitWtsApi())) return 9;
    freerdp_peer *peer=freerdp_peer_new(remote);
    if(!peer || !freerdp_peer_context_new(peer)) return 5;
    rdpSettings *s=peer->context->settings;
    rdpPrivateKey *pk=freerdp_key_new_from_file_enc(argv[1],NULL);
    rdpCertificate *cert=freerdp_certificate_new_from_file(argv[2]);
    if(!pk||!cert || !freerdp_settings_set_pointer_len(s,FreeRDP_RdpServerRsaKey,pk,1) ||
       !freerdp_settings_set_pointer_len(s,FreeRDP_RdpServerCertificate,cert,1) ||
       !freerdp_settings_set_string(s,FreeRDP_NtlmSamFile,argv[3]) ||
       !freerdp_settings_set_bool(s,FreeRDP_RdpSecurity,FALSE) ||
       !freerdp_settings_set_bool(s,FreeRDP_TlsSecurity,FALSE) ||
       !freerdp_settings_set_bool(s,FreeRDP_NlaSecurity,TRUE) ||
       !freerdp_settings_set_bool(s,FreeRDP_ExtSecurity,FALSE) ||
       !freerdp_settings_set_uint32(s,FreeRDP_ColorDepth,32)) return 6;
    HANDLE vcm=gfx_test?WTSOpenServerA((LPSTR)peer->context):NULL;
    RdpgfxServerContext *gfx=NULL;
    if(gfx_test && (!vcm || vcm==INVALID_HANDLE_VALUE ||
        !freerdp_settings_set_bool(s,FreeRDP_SupportGraphicsPipeline,TRUE))) return 10;
    peer->PostConnect=ready;
    peer->Activate=paint;
    peer->context->input->KeyboardEvent=key;
    peer->context->input->MouseEvent=mouse;
    if(!peer->Initialize(peer)) return 7;
    for(;;) {
        HANDLE handles[32];
        DWORD n=peer->GetEventHandles(peer,handles,31);
        if(vcm) handles[n++]=WTSVirtualChannelManagerGetEventHandle(vcm);
        if(!n || WaitForMultipleObjects(n,handles,FALSE,30000)==WAIT_FAILED ||
            !peer->CheckFileDescriptor(peer)) break;
        if(vcm && activated) {
            if(!WTSVirtualChannelManagerCheckFileDescriptor(vcm)) break;
            if(!gfx && WTSVirtualChannelManagerGetDrdynvcState(vcm)==DRDYNVC_STATE_READY) {
                gfx=rdpgfx_server_context_new(vcm);
                if(!gfx) return 11;
                gfx->rdpcontext=peer->context;
                gfx->CapsAdvertise=advertise;
                if(!gfx->Initialize(gfx,FALSE) || !gfx->Open(gfx)) return 12;
            }
        }
    }
    if(gfx) rdpgfx_server_context_free(gfx);
    if(vcm) WTSCloseServer(vcm);
    peer->Disconnect(peer);
    freerdp_peer_context_free(peer);
    freerdp_peer_free(peer);
    return 0;
}
