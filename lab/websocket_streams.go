//go:build streamtest

package main

import (
	"net/http"
	"time"

	"github.com/gorilla/websocket"
	"k8s.io/client-go/tools/portforward"
	"k8s.io/streaming/pkg/httpstream"
	"k8s.io/streaming/pkg/httpstream/spdy"
)

func init() { testWebsocket = websocketRegression }

func websocketRegression(w http.ResponseWriter, r *http.Request, isExec bool, onStream httpstream.NewStreamHandler) httpstream.Connection {
	protocol := "SPDY/3.1+portforward.k8s.io"
	if isExec {
		protocol = "v5.channel.k8s.io"
	}
	u := websocket.Upgrader{Subprotocols: []string{protocol}, HandshakeTimeout: 3 * time.Second}
	ws, err := u.Upgrade(w, r, nil)
	if err != nil {
		return nil
	}
	if ws.Subprotocol() != protocol {
		ws.Close()
		return nil
	}
	if isExec {
		defer ws.Close()
		ws.WriteMessage(websocket.BinaryMessage, append([]byte{1}, []byte("fixture stdout\n")...))
		ws.WriteMessage(websocket.BinaryMessage, append([]byte{3}, []byte(successStatus)...))
		ws.WriteControl(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""), time.Now().Add(time.Second))
		return nil
	}
	conn, err := spdy.NewServerConnection(portforward.NewTunnelingConnection("fixture", ws), onStream)
	if err != nil {
		ws.Close()
		return nil
	}
	return conn
}
