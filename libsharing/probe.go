package libsharing

import (
	"context"
	"net"
	"slices"
	"strconv"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
)

var probeTimeout = 6 * time.Second

func withProbeTimeout(ctx context.Context) (context.Context, context.CancelFunc) {
	return context.WithTimeout(ctx, probeTimeout)
}

type ServerProbe struct {
	Protocol int32
	Port     int32

	Fingerprint string

	SupportsAccount bool

	SupportsRequestControl bool
	SupportsRequestObserve bool

	SupportsVNCPassword bool

	SupportsNoPassword bool

	ErrorCode    int32
	ErrorMessage string

	viaProxyTunnel bool
}

type ProbeRequest struct {
	CheckOwnScreen bool

	ctx    context.Context
	cancel context.CancelFunc
}

func NewProbeRequest() *ProbeRequest {
	ctx, cancel := context.WithCancel(context.Background())
	return &ProbeRequest{ctx: ctx, cancel: cancel}
}

func (r *ProbeRequest) Cancel() {
	r.cancel()
}

func (r *ProbeRequest) ProbeServer(host string, port int32) *ServerProbe {
	return r.probeServer(r.ctx, host, port)
}

func (r *ProbeRequest) ProbeRDPServer(host string, port int32) *ServerProbe {
	return r.probeRDP(r.ctx, host, port, false)
}

func (r *ProbeRequest) probeServer(ctx context.Context, host string, port int32) *ServerProbe {
	ctx, cancel := withProbeTimeout(ctx)
	defer cancel()
	dialHost := resolveDialHost(ctx, host)
	if r.CheckOwnScreen {
		err := checkOwnScreen(ctx, dialHost, port)
		if err != nil {
			code, message := classifyError(err)
			return &ServerProbe{ErrorCode: code, ErrorMessage: message}
		}
	}
	result, err := rfb.ProbeWithResult(ctx, rfb.Options{
		Address: net.JoinHostPort(dialHost, strconv.Itoa(int(port))),
		Logger:  newLogger(),
	})
	if err != nil {
		code, message := classifyError(err)
		return &ServerProbe{ErrorCode: code, ErrorMessage: message}
	}
	methods := result.Methods
	offers := func(preferred []rfb.Method) bool {
		return slices.ContainsFunc(preferred, func(method rfb.Method) bool {
			return slices.Contains(methods, method)
		})
	}
	return &ServerProbe{
		Protocol:               ProtocolRFB,
		Port:                   port,
		Fingerprint:            result.Fingerprint,
		SupportsAccount:        offers(rfb.AccountMethods(host)),
		SupportsRequestControl: slices.Contains(methods, rfb.Method{Type: rfb.SecurityAskControl}),
		SupportsRequestObserve: slices.Contains(methods, rfb.Method{Type: rfb.SecurityAskObserve}),
		SupportsVNCPassword:    offers(rfb.PasswordMethods),
		SupportsNoPassword:     offers(rfb.NoPasswordMethods),
		viaProxyTunnel:         result.ViaProxyTunnel,
	}
}

type LoginCheck struct {
	SupportsHighPerformance bool

	Fingerprint string

	ErrorCode    int32
	ErrorMessage string
}

func (r *ProbeRequest) CheckLogin(options *SessionOptions) *LoginCheck {
	if options.Protocol == ProtocolRDP {
		fingerprint, err := checkRDPLogin(r.ctx, options)
		code, message := classifyError(err)
		return &LoginCheck{Fingerprint: fingerprint, ErrorCode: code, ErrorMessage: message}
	}
	var fingerprint string
	rfbOptions, err := rfbOptions(options, func(seen string) { fingerprint = seen })
	if err != nil {
		code, message := classifyError(err)
		return &LoginCheck{ErrorCode: code, ErrorMessage: message}
	}
	rfbOptions.Address = net.JoinHostPort(resolveDialHost(r.ctx, options.Host), strconv.Itoa(int(options.Port)))
	info, err := rfb.CheckLogin(r.ctx, rfbOptions)
	if err != nil {
		code, message := classifyError(err)
		return &LoginCheck{Fingerprint: fingerprint, ErrorCode: code, ErrorMessage: message}
	}
	return &LoginCheck{SupportsHighPerformance: newServerInfo(info, options.Platform).SupportsHighPerformance, Fingerprint: fingerprint}
}
