// This executable uses the unmodified upstream Go compiler and standard library.
// It tests guest kernel behavior; it does not proxy any operation to the host.
package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"
)

func check(ok bool, format string, args ...any) {
	if !ok {
		fmt.Fprintf(os.Stderr, "GO FAIL: "+format+"\n", args...)
		os.Exit(1)
	}
}

func must(err error, operation string) { check(err == nil, "%s: %v", operation, err) }

func memory() {
	blocks := make([][]byte, 32)
	for i := range blocks {
		blocks[i] = make([]byte, 256*1024)
		for j := 0; j < len(blocks[i]); j += 4096 {
			blocks[i][j] = byte(i + j/4096)
		}
	}
	runtime.GC()
	for i := range blocks {
		for j := 0; j < len(blocks[i]); j += 4096 {
			check(blocks[i][j] == byte(i+j/4096), "live heap content changed at %d/%d", i, j)
		}
	}
	blocks = nil
	runtime.GC()
	debug.FreeOSMemory()
	reuse := make([]byte, 4*1024*1024)
	for i := 0; i < len(reuse); i += 4096 {
		check(reuse[i] == 0, "reused heap is not zero at %d", i)
	}
	runtime.KeepAlive(reuse)
	fmt.Println("PASS GO heap allocation, garbage collection, scavenging and zeroed reuse")
}

func threads() {
	old := runtime.GOMAXPROCS(2)
	defer runtime.GOMAXPROCS(old)
	var total atomic.Int64
	var workers sync.WaitGroup
	start := make(chan struct{})
	for i := 0; i < 64; i++ {
		workers.Add(1)
		go func() {
			defer workers.Done()
			<-start
			for j := 0; j < 1000; j++ {
				total.Add(1)
				if j%31 == 0 {
					runtime.Gosched()
				}
			}
		}()
	}
	close(start)
	workers.Wait()
	check(total.Load() == 64000, "lost concurrent updates: %d", total.Load())
	identities := make(chan int, 4)
	release := make(chan struct{})
	for i := 0; i < 4; i++ {
		workers.Add(1)
		go func() {
			defer workers.Done()
			runtime.LockOSThread()
			identities <- syscall.Gettid()
			<-release
			runtime.UnlockOSThread()
		}()
	}
	seen := make(map[int]bool)
	for i := 0; i < 4; i++ {
		tid := <-identities
		check(tid > 0 && !seen[tid], "locked goroutines share TID %d", tid)
		seen[tid] = true
	}
	close(release)
	workers.Wait()
	fmt.Println("PASS GO goroutines, channels, atomics and four independent OS threads")
}

func clocksAndSignals() {
	start := time.Now()
	timer := time.NewTimer(20 * time.Millisecond)
	<-timer.C
	check(time.Since(start) >= 20*time.Millisecond, "timer fired before deadline")
	timer.Reset(20 * time.Millisecond)
	<-timer.C
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGUSR1)
	must(syscall.Kill(os.Getpid(), syscall.SIGUSR1), "send process signal")
	select {
	case s := <-signals:
		check(s == syscall.SIGUSR1, "wrong signal %v", s)
	case <-time.After(time.Second):
		check(false, "signal notification timed out")
	}
	signal.Stop(signals)
	fmt.Println("PASS GO monotonic timers, timer reuse and os/signal delivery")
}

func filesAndRandom() {
	dir := "/tmp/go-runtime"
	must(os.Mkdir(dir, 0755), "create directory")
	contents := bytes.Repeat([]byte("Kamome Go file IO\n"), 2000)
	must(os.WriteFile(dir+"/input", contents, 0640), "write file")
	got, err := os.ReadFile(dir + "/input")
	must(err, "read file")
	check(bytes.Equal(got, contents), "file contents differ")
	must(os.Rename(dir+"/input", dir+"/output"), "rename file")
	entries, err := os.ReadDir(dir)
	must(err, "read directory")
	check(len(entries) == 1 && entries[0].Name() == "output", "wrong directory entries %v", entries)
	info, err := os.Stat(dir + "/output")
	must(err, "stat file")
	check(info.Size() == int64(len(contents)), "wrong file size %d", info.Size())
	first, second := make([]byte, 64), make([]byte, 64)
	_, err = rand.Read(first)
	must(err, "read random bytes")
	_, err = rand.Read(second)
	must(err, "read more random bytes")
	check(!bytes.Equal(first, second), "random reads were identical")
	must(os.Remove(dir+"/output"), "remove file")
	must(os.Remove(dir), "remove directory")
	fmt.Println("PASS GO filesystem, directory iteration, metadata and crypto/rand")
}

func process() {
	cmd := exec.Command("/bin/sh", "-c", "printf GO_CHILD; exit 7")
	output, err := cmd.CombinedOutput()
	failure, ok := err.(*exec.ExitError)
	check(ok && failure.ExitCode() == 7 && string(output) == "GO_CHILD", "exec/wait: output=%q error=%v", output, err)
	fmt.Println("PASS GO os/exec, descriptor pipes and child exit status")
}

func procFiles() {
	readFile := func(path string) string {
		data, err := os.ReadFile(path)
		must(err, "read "+path)
		return string(data)
	}
	pid := strconv.Itoa(os.Getpid())
	status := readFile("/proc/self/status")
	check(strings.Contains(status, "\nPid:\t"+pid+"\n") && strings.Contains(status, "\nTgid:\t"+pid+"\n"), "proc status does not match current process: %q", status)
	check(strings.Contains(readFile("/proc/"+pid+"/status"), "\nPid:\t"+pid+"\n"), "numeric PID lookup differs from self")
	stat := readFile("/proc/self/stat")
	end := strings.LastIndex(stat, ")")
	check(strings.HasPrefix(stat, pid+" (") && end > 0 && len(strings.Fields(stat[end+1:])) == 50, "invalid 52-field proc stat: %q", stat)
	executable, err := os.Executable()
	must(err, "resolve executable link")
	check(executable == "/bin/go-runtime-test", "wrong proc executable %q", executable)
	check(readFile("/sys/devices/system/cpu/online") == "0\n", "wrong online CPU set")
	cpuInfo := readFile("/proc/cpuinfo")
	check(strings.Contains(cpuInfo, "CPU architecture: 8\n") && strings.Contains(cpuInfo, "CPU part\t: 0xd03\n"), "wrong actual Cortex-A53 CPU identity: %q", cpuInfo)
	var system syscall.Sysinfo_t
	must(syscall.Sysinfo(&system), "read live kernel sysinfo")
	check(system.Unit == 1 && system.Totalram > 0 && system.Freeram <= system.Totalram && system.Sharedram <= system.Totalram && system.Procs > 0, "invalid live sysinfo: %+v", system)
	check(system.Totalswap == 0 && system.Freeswap == 0 && system.Totalhigh == 0, "unimplemented swap/highmem advertised: %+v", system)
	check(strings.Contains(readFile("/proc/self/cgroup"), "1:devices:/\n"), "missing actual devices hierarchy membership")
	check(strings.Contains(readFile("/proc/self/mountinfo"), " - cgroup cgroup rw,devices\n"), "missing actual devices mount")
	check(strings.Contains(readFile("/proc/cgroups"), "devices\t1\t"), "missing live devices controller")
	_, err = os.Stat("/proc/self/ns/cgroup")
	check(os.IsNotExist(err), "unimplemented cgroup namespace was advertised: %v", err)

	directory, err := syscall.Open("/proc/self", syscall.O_RDONLY|syscall.O_DIRECTORY|syscall.O_CLOEXEC, 0)
	must(err, "open process directory")
	fd, err := syscall.Openat(directory, "status", syscall.O_RDONLY|syscall.O_CLOEXEC, 0)
	must(err, "relative proc openat")
	file := os.NewFile(uintptr(fd), "status")
	snapshot, err := io.ReadAll(file)
	must(err, "read proc snapshot")
	_, err = file.Seek(0, io.SeekStart)
	must(err, "seek proc snapshot")
	prefix := make([]byte, 7)
	_, err = io.ReadFull(file, prefix)
	must(err, "read proc prefix")
	duplicate, err := syscall.Dup(fd)
	must(err, "duplicate proc description")
	duplicateFile := os.NewFile(uintptr(duplicate), "status-dup")
	rest, err := io.ReadAll(duplicateFile)
	must(err, "read proc shared offset")
	check(bytes.Equal(append(prefix, rest...), snapshot), "dup did not share proc snapshot and offset")
	must(duplicateFile.Close(), "close proc duplicate")
	must(file.Close(), "close proc status")
	must(syscall.Close(directory), "close proc directory")

	mapped := func(text string, address uint64) bool {
		for _, line := range strings.Split(text, "\n") {
			fields := strings.Fields(line)
			if len(fields) == 0 {
				continue
			}
			bounds := strings.Split(fields[0], "-")
			check(len(bounds) == 2, "invalid proc maps line %q", line)
			start, e1 := strconv.ParseUint(bounds[0], 16, 64)
			end, e2 := strconv.ParseUint(bounds[1], 16, 64)
			check(e1 == nil && e2 == nil && start < end, "invalid proc maps bounds %q", line)
			if start <= address && address < end {
				return true
			}
		}
		return false
	}
	maps, err := os.Open("/proc/self/maps")
	must(err, "open old maps snapshot")
	old, err := io.ReadAll(maps)
	must(err, "read old maps")
	pages, err := syscall.Mmap(-1, 0, 8192, syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_PRIVATE|syscall.MAP_ANON)
	must(err, "map proc probe pages")
	address := uint64(uintptr(unsafe.Pointer(&pages[0])))
	pages[0] = 42
	check(!mapped(string(old), address) && mapped(readFile("/proc/self/maps"), address), "maps did not reflect a real new mapping")
	_, err = maps.Seek(0, io.SeekStart)
	must(err, "rewind old maps")
	oldAgain, err := io.ReadAll(maps)
	must(err, "reread old maps")
	check(bytes.Equal(old, oldAgain), "opened maps snapshot changed during partial reads")
	must(maps.Close(), "close old maps")
	must(syscall.Munmap(pages), "unmap proc probe pages")
	check(!mapped(readFile("/proc/self/maps"), address), "unmapped reservation remains in maps")
	err = os.WriteFile("/proc/self/status", []byte("forged"), 0600)
	check(err != nil, "proc status accepted forged data")
	err = os.Mkdir("/proc/go-forged", 0700)
	check(err != nil, "proc accepted a forged directory")
	fmt.Println("PASS GO live proc metadata, VM maps, readonly mounts and shared snapshot offsets")
}

func fileLocks() {
	path := "/tmp/go-flock"
	first, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR|os.O_TRUNC, 0600)
	must(err, "create flock test")
	second, err := os.OpenFile(path, os.O_RDWR, 0)
	must(err, "independently open flock test")
	a, b := int(first.Fd()), int(second.Fd())
	must(syscall.Flock(a, syscall.LOCK_EX|syscall.LOCK_NB), "exclusive first flock")
	check(syscall.Flock(b, syscall.LOCK_EX|syscall.LOCK_NB) == syscall.EWOULDBLOCK, "independent OFD bypassed exclusive flock")
	duplicate, err := syscall.Dup(a)
	must(err, "duplicate locked description")
	must(first.Close(), "close original locked descriptor")
	check(syscall.Flock(b, syscall.LOCK_EX|syscall.LOCK_NB) == syscall.EWOULDBLOCK, "dup did not preserve flock ownership")
	must(syscall.Flock(duplicate, syscall.LOCK_UN), "unlock through duplicate")
	must(syscall.Close(duplicate), "close lock duplicate")
	must(syscall.Flock(b, syscall.LOCK_SH), "shared second flock")
	third, err := os.OpenFile(path, os.O_RDWR, 0)
	must(err, "third flock description")
	c := int(third.Fd())
	must(syscall.Flock(c, syscall.LOCK_SH|syscall.LOCK_NB), "coexisting shared flock")
	check(syscall.Flock(b, syscall.LOCK_EX|syscall.LOCK_NB) == syscall.EWOULDBLOCK, "exclusive upgrade ignored other shared lock")
	must(syscall.Flock(c, syscall.LOCK_EX|syscall.LOCK_NB), "failed upgrade released previous shared lock")
	must(syscall.Flock(c, syscall.LOCK_UN), "unlock third flock")
	must(syscall.Flock(b, syscall.LOCK_EX), "exclusive before blocking waiter")
	entered := make(chan struct{})
	finished := make(chan error, 1)
	go func() {
		close(entered)
		finished <- syscall.Flock(c, syscall.LOCK_EX)
	}()
	<-entered
	select {
	case err := <-finished:
		check(false, "contended blocking flock returned early: %v", err)
	case <-time.After(20 * time.Millisecond):
	}
	must(second.Close(), "last close releases flock")
	select {
	case err := <-finished:
		must(err, "blocking flock resumes after last close")
	case <-time.After(time.Second):
		check(false, "blocking flock never resumed")
	}
	must(syscall.Flock(c, syscall.LOCK_UN), "unlock resumed flock")
	must(third.Close(), "close third flock")
	must(os.Remove(path), "remove flock test")
	fmt.Println("PASS GO flock contention, shared locks, dup lifetime, upgrade and blocking wakeup")
}

func httpUnix() {
	httpStream("unix", "/tmp/go-api.sock", "PASS GO net/http over Unix sockets, JSON, large streaming body and shutdown")
}

func httpLoopback() {
	httpStream("tcp4", "127.0.0.1:0", "PASS GO net/http over IPv4 loopback, JSON, large streaming body and shutdown")
}

func httpStream(network, address, marker string) {
	listener, err := net.Listen(network, address)
	must(err, "listen on stream socket")
	endpoint := listener.Addr().String()
	payload := bytes.Repeat([]byte("shared-runtime-"), 12000)
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/info" {
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"kernel": "Kamome", "runtime": runtime.Version(), "pid": os.Getpid()})
			return
		}
		if r.URL.Path == "/echo" {
			// HTTP/1 otherwise drains the unread request before writing a response.
			must(http.NewResponseController(w).EnableFullDuplex(), "enable HTTP full duplex")
			_, err := io.Copy(w, r.Body)
			must(err, "stream HTTP echo")
			return
		}
		http.NotFound(w, r)
	})
	server := &http.Server{Handler: handler}
	stopped := make(chan error, 1)
	go func() { stopped <- server.Serve(listener) }()
	transport := &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, endpoint)
	}}
	client := &http.Client{Transport: transport, Timeout: 3 * time.Second}
	response, err := client.Get("http://kamome/info")
	must(err, "HTTP GET through stream socket")
	var info map[string]any
	must(json.NewDecoder(response.Body).Decode(&info), "decode JSON response")
	must(response.Body.Close(), "close HTTP response")
	check(response.StatusCode == 200 && info["kernel"] == "Kamome", "wrong HTTP response %d %v", response.StatusCode, info)
	response, err = client.Post("http://kamome/echo", "application/octet-stream", bytes.NewReader(payload))
	must(err, "HTTP POST through stream socket")
	got, err := io.ReadAll(response.Body)
	must(err, "read HTTP payload")
	must(response.Body.Close(), "close HTTP payload")
	check(response.StatusCode == 200 && bytes.Equal(got, payload), "HTTP payload corruption: %d/%d", len(got), len(payload))
	transport.CloseIdleConnections()
	must(server.Close(), "close HTTP server")
	check(<-stopped == http.ErrServerClosed, "HTTP server did not shut down cleanly")
	fmt.Println(marker)
}

func main() {
	fmt.Printf("Go runtime test: %s %s/%s\n", runtime.Version(), runtime.GOOS, runtime.GOARCH)
	mode := "all"
	if len(os.Args) > 1 {
		mode = os.Args[1]
	}
	tests := []struct {
		name string
		run  func()
	}{
		{"memory", memory}, {"threads", threads}, {"time", clocksAndSignals},
		{"files", filesAndRandom}, {"process", process}, {"http", httpUnix},
		{"tcp", httpLoopback},
		{"proc", procFiles},
		{"flock", fileLocks},
	}
	ran := false
	for _, test := range tests {
		if mode == "all" || mode == test.name {
			test.run()
			ran = true
		}
	}
	check(ran, "unknown test mode %q", mode)
	fmt.Println("GO RUNTIME TESTS PASSED")
}
