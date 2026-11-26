package main

import (
	"fmt"
	"runtime"
)

func main() {
	fmt.Printf("GO HELLO PASS %s %s/%s\n", runtime.Version(), runtime.GOOS, runtime.GOARCH)
}
