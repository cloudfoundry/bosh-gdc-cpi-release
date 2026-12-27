// Copyright 2025 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package s3

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go/aws"
	"github.com/aws/aws-sdk-go/aws/awserr"
	"github.com/aws/aws-sdk-go/aws/request"
	"github.com/aws/aws-sdk-go/service/s3"
	"github.com/aws/aws-sdk-go/service/s3/s3iface"
)

type fakeS3API struct {
	s3iface.S3API
	deleteWithCtxFn func(ctx aws.Context, input *s3.DeleteObjectInput, opts ...request.Option) (*s3.DeleteObjectOutput, error)
}

func (f *fakeS3API) DeleteObjectWithContext(ctx aws.Context, input *s3.DeleteObjectInput, opts ...request.Option) (*s3.DeleteObjectOutput, error) {
	return f.deleteWithCtxFn(ctx, input, opts...)
}

func TestDeleteObject_Succeed(t *testing.T) {
	var gotCtx aws.Context
	var gotInput *s3.DeleteObjectInput

	versionID := "v1"
	deleteMarker := true
	client := &s3Client{
		s3API: &fakeS3API{
			deleteWithCtxFn: func(ctx aws.Context, input *s3.DeleteObjectInput, _ ...request.Option) (*s3.DeleteObjectOutput, error) {
				gotCtx = ctx
				gotInput = input
				return &s3.DeleteObjectOutput{
					DeleteMarker: &deleteMarker,
					VersionId:    &versionID,
				}, nil
			},
		},
	}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	out, err := client.DeleteObject(ctx, DeleteObjectInput{
		BucketFqn: "test-bucket-fqn",
		ObjectKey: "stemcell-1-743-aa937100",
		VersionId: &versionID,
	})
	if err != nil {
		t.Fatalf("DeleteObject returned unexpected error: %v", err)
	}
	if gotCtx != ctx {
		t.Fatalf("expected context to be forwarded to DeleteObjectWithContext")
	}
	if gotInput == nil || aws.StringValue(gotInput.Bucket) != "test-bucket-fqn" || aws.StringValue(gotInput.Key) != "stemcell-1-743-aa937100" || aws.StringValue(gotInput.VersionId) != versionID {
		t.Fatalf("unexpected s3.DeleteObjectInput: %+v", gotInput)
	}
	if out == nil || !aws.BoolValue(out.DeleteMarker) || aws.StringValue(out.VersionId) != versionID {
		t.Fatalf("unexpected DeleteObjectOutput: %+v", out)
	}
}

func TestDeleteObject_NilContextAndNilOutput(t *testing.T) {
	var gotCtx aws.Context
	client := &s3Client{
		s3API: &fakeS3API{
			deleteWithCtxFn: func(ctx aws.Context, _ *s3.DeleteObjectInput, _ ...request.Option) (*s3.DeleteObjectOutput, error) {
				gotCtx = ctx
				return nil, nil
			},
		},
	}

	//nolint:staticcheck // intentionally verifying nil-context fallback
	out, err := client.DeleteObject(nil, DeleteObjectInput{
		BucketFqn: "test-bucket-fqn",
		ObjectKey: "stemcell-key",
	})
	if err != nil {
		t.Fatalf("DeleteObject returned unexpected error: %v", err)
	}
	if gotCtx == nil {
		t.Fatal("expected nil context to default to non-nil context")
	}
	if out == nil {
		t.Fatal("expected non-nil DeleteObjectOutput")
	}
}

func TestDeleteObject_MapsAWSError(t *testing.T) {
	client := &s3Client{
		s3API: &fakeS3API{
			deleteWithCtxFn: func(_ aws.Context, _ *s3.DeleteObjectInput, _ ...request.Option) (*s3.DeleteObjectOutput, error) {
				return nil, awserr.New(ErrorCodeS3AccessDenied, "forbidden", nil)
			},
		},
	}

	_, err := client.DeleteObject(context.Background(), DeleteObjectInput{
		BucketFqn: "test-bucket-fqn",
		ObjectKey: "stemcell-key",
	})
	if !errors.Is(err, ErrorS3AccessDenied) {
		t.Fatalf("expected ErrorS3AccessDenied, got: %v", err)
	}
	if !strings.Contains(err.Error(), "test-bucket-fqn") || strings.Contains(err.Error(), "stemcell-key") {
		t.Fatalf("expected error to reference bucket FQN rather than object key, got: %v", err)
	}
}

func TestDeleteObject_HonorsContextDeadline(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		<-r.Context().Done()
	}))
	defer server.Close()

	client, err := NewGDCS3Client(&Config{
		AccessKeyId:      "test-access-key",
		SecretAccessKey:  "test-secret-key",
		EndpointUrl:      server.URL,
		Region:           "org-1",
		CustomHttpClient: server.Client(),
	})
	if err != nil {
		t.Fatalf("NewGDCS3Client returned unexpected error: %v", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 250*time.Millisecond)
	defer cancel()

	_, err = client.DeleteObject(ctx, DeleteObjectInput{
		BucketFqn: "test-bucket-fqn",
		ObjectKey: "stemcell-key",
	})
	if err == nil {
		t.Fatal("expected context deadline error, got nil")
	}

	var aerr awserr.Error
	if !errors.As(err, &aerr) {
		t.Fatalf("expected awserr.Error, got %T: %v", err, err)
	}
	if aerr.Code() != request.CanceledErrorCode {
		t.Fatalf("expected error code %q, got %q (%v)", request.CanceledErrorCode, aerr.Code(), err)
	}
	if !errors.Is(aerr.OrigErr(), context.DeadlineExceeded) {
		t.Fatalf("expected orig err context.DeadlineExceeded, got %v", aerr.OrigErr())
	}
}
