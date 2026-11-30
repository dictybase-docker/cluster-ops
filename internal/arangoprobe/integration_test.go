//go:build integration

package arangoprobe

import (
	"context"
	"fmt"
	"os"
	"testing"
	"time"

	E "github.com/IBM/fp-go/v2/either"
	F "github.com/IBM/fp-go/v2/function"
	"github.com/dictybase-docker/cluster-ops/internal/kube"
	"github.com/stretchr/testify/require"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
	"k8s.io/apimachinery/pkg/util/wait"
)

// fakeArangoScript is a stand-in coordinator: it checks Basic auth and
// answers the two endpoints the probes call.
const fakeArangoScript = `
import base64, json
from http.server import BaseHTTPRequestHandler, HTTPServer
EXPECTED = "Basic " + base64.b64encode(b"root:it-pass").decode()
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get("Authorization") != EXPECTED:
            self.send_response(401); self.end_headers(); return
        if self.path == "/_db/_system/_api/database":
            body = {"error": False, "code": 200, "result": ["_system", "content"]}
        elif self.path.startswith("/_db/content/_api/collection"):
            body = {"error": False, "code": 200, "result": [{"name": "serialized_json", "isSystem": False}]}
        else:
            self.send_response(404); self.end_headers(); return
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
HTTPServer(("", 8529), H).serve_forever()
`

func integrationClients(t *testing.T) kube.Clients {
	t.Helper()
	clients, err := E.UnwrapError(kube.NewClients(os.Getenv("KUBECONFIG"), os.Getenv("KUBE_CONTEXT")))
	require.NoError(t, err)
	return clients
}

func disposableNamespace(t *testing.T, clients kube.Clients) string {
	t.Helper()
	ns := &corev1.Namespace{}
	ns.Name = fmt.Sprintf("arangoprobe-it-%d", time.Now().UnixNano())
	_, err := clients.Kube.CoreV1().Namespaces().Create(context.Background(), ns, metav1.CreateOptions{})
	require.NoError(t, err)
	t.Cleanup(func() {
		_ = clients.Kube.CoreV1().Namespaces().Delete(context.Background(), ns.Name, metav1.DeleteOptions{})
	})
	return ns.Name
}

func deployFakeArango(t *testing.T, clients kube.Clients, ns string) {
	t.Helper()
	ctx := context.Background()
	sec := &corev1.Secret{}
	sec.Name = DefaultSecret
	sec.Data = map[string][]byte{DefaultPasswordKey: []byte("it-pass")}
	_, err := clients.Kube.CoreV1().Secrets(ns).Create(ctx, sec, metav1.CreateOptions{})
	require.NoError(t, err)

	pod := &corev1.Pod{}
	pod.Name = "fake-arango"
	pod.Labels = map[string]string{"app": "fake-arango"}
	ctr := corev1.Container{}
	ctr.Name = "arango"
	ctr.Image = "python:3.12-alpine"
	ctr.ImagePullPolicy = corev1.PullIfNotPresent
	ctr.Command = []string{"python3", "-c", fakeArangoScript}
	ctr.Ports = []corev1.ContainerPort{{ContainerPort: ArangoPort}}
	ctr.ReadinessProbe = &corev1.Probe{}
	ctr.ReadinessProbe.TCPSocket = &corev1.TCPSocketAction{Port: intstr.FromInt(ArangoPort)}
	pod.Spec.Containers = []corev1.Container{ctr}
	_, err = clients.Kube.CoreV1().Pods(ns).Create(ctx, pod, metav1.CreateOptions{})
	require.NoError(t, err)

	svc := &corev1.Service{}
	svc.Name = DefaultService
	svc.Spec.Selector = pod.Labels
	svc.Spec.Ports = []corev1.ServicePort{{Port: ArangoPort, TargetPort: intstr.FromInt(ArangoPort)}}
	_, err = clients.Kube.CoreV1().Services(ns).Create(ctx, svc, metav1.CreateOptions{})
	require.NoError(t, err)

	require.NoError(t, wait.PollUntilContextTimeout(ctx, time.Second, 2*time.Minute, true,
		func(ctx context.Context) (bool, error) {
			got, err := clients.Kube.CoreV1().Pods(ns).Get(ctx, pod.Name, metav1.GetOptions{})
			if err != nil {
				return false, nil
			}
			for _, c := range got.Status.Conditions {
				if c.Type == corev1.PodReady && c.Status == corev1.ConditionTrue {
					return true, nil
				}
			}
			return false, nil
		}))
}

func TestIntegrationProbesOverRealPortForward(t *testing.T) {
	clients := integrationClients(t)
	ns := disposableNamespace(t, clients)
	deployFakeArango(t, clients, ns)

	cfg := F.Pipe8(
		Config{},
		ConfigClientsLens.Set(clients),
		ConfigOpenerLens.Set(ForwardTunnelOpener(30*time.Second)),
		ConfigNamespaceLens.Set(ns),
		ConfigServiceLens.Set(DefaultService),
		ConfigSecretNameLens.Set(DefaultSecret),
		ConfigUserLens.Set(DefaultUser),
		ConfigPasswordKeyLens.Set(DefaultPasswordKey),
		ConfigDatabaseLens.Set("content"),
	)
	ctx := context.Background()

	got, err := E.UnwrapError(CheckDatabaseExists(ctx, cfg)())
	require.NoError(t, err)
	require.Equal(t, DatabasePresent, got)

	got, err = E.UnwrapError(CheckDatabaseExists(ctx, F.Pipe1(cfg, ConfigDatabaseLens.Set("order")))())
	require.NoError(t, err)
	require.Equal(t, DatabaseAbsent, got)

	count, err := E.UnwrapError(CheckDatabaseHasCollections(ctx, cfg)())
	require.NoError(t, err)
	require.Equal(t, 1, count)
}
