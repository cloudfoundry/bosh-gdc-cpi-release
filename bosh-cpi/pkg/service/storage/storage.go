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

package storage

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"fmt"
	"net/http"
	"os"
	"time"

	cfboshlog "github.com/cloudfoundry/bosh-gdc-cpi-release/bosh-cpi/pkg/logger"
	"sigs.k8s.io/controller-runtime/pkg/client"

	"github.com/cloudfoundry/bosh-gdc-cpi-release/bosh-cpi/pkg/config"

	"github.com/cloudfoundry/bosh-gdc-cpi-release/bosh-cpi/pkg/gdc/s3"
	objectv1 "github.com/googlecloudplatform/google-distributed-cloud-apis/pkg/apis/public/object/v1"
)

const (
	s3TimeoutInSeconds = 100
)

type Storage struct {
	client      client.Client
	logger      cfboshlog.Logger
	projectID   string
	credentials *credentials
}

type UploadOptions struct {
	// name of the object after being uploaded to object storage
	ObjectName string
	// local path of the file to be uploaded
	FilePath string
	// object storage bucket name
	BucketName string
}

type DeleteOptions struct {
	// name of the object in object storage
	ObjectName string
	// object storage bucket name
	BucketName string
}

type storageClient struct {
	// http client used to call GDCH object storage's S3 compatible rest APIs
	S3Client s3.Client
	// object storage bucket object
	Bucket *objectv1.Bucket
	// transport owned by this client so callers can close idle connections
	transport *http.Transport
}

type credentials struct {
	accessKeyId     string
	secretAccessKey string
	certs           *[]byte
}

func NewGDCStorage(
	cloudClient client.Client,
	logger cfboshlog.Logger, projectID string,
	serviceAccount string,
	encodedTLSCerts string,
	s3Credential *config.S3Credential,
) (*Storage, error) {
	storage := &Storage{
		client:    cloudClient,
		logger:    logger,
		projectID: projectID,
	}

	tlsCertificate, err := base64.StdEncoding.DecodeString(encodedTLSCerts)
	if err != nil {
		return nil, fmt.Errorf("decode TLS certificates: %w", err)
	}
	accessKeyID, err := base64.StdEncoding.DecodeString(s3Credential.AccessKeyID)
	if err != nil {
		return nil, fmt.Errorf("decode access key ID: %w", err)
	}
	accessKey, err := base64.StdEncoding.DecodeString(s3Credential.AccessKey)
	if err != nil {
		return nil, fmt.Errorf("decode secret access key: %w", err)
	}

	storage.credentials = &credentials{
		accessKeyId:     string(accessKeyID),
		secretAccessKey: string(accessKey),
		certs:           &tlsCertificate,
	}

	return storage, nil
}

// Upload local file as object to specified GDCH object storage bucket.
func (s *Storage) UploadFromLocalPath(opts *UploadOptions) error {
	sc, err := s.getS3ClientOnBucket(context.Background(), opts.BucketName)
	if err != nil {
		return fmt.Errorf("unable to set up S3 client: %w", err)
	}
	if sc.transport != nil {
		defer sc.transport.CloseIdleConnections()
	}

	file, err := os.Open(opts.FilePath)
	if err != nil {
		return fmt.Errorf("open source file at %q: %w", opts.FilePath, err)
	}
	defer file.Close()

	input := s3.UploadObjectInput{
		BucketFqn: sc.Bucket.Status.FullyQualifiedName,
		Key:       opts.ObjectName,
		Reader:    file,
	}

	if _, err := sc.S3Client.UploadObject(input); err != nil {
		return fmt.Errorf("unable to upload source file at %q to bucket: %w", opts.FilePath, err)
	}
	return nil
}

// DeleteObject removes an object from the specified GDCH object storage bucket.
func (s *Storage) DeleteObject(ctx context.Context, opts *DeleteOptions) error {
	sc, err := s.getS3ClientOnBucket(ctx, opts.BucketName)
	if err != nil {
		return fmt.Errorf("unable to set up S3 client: %w", err)
	}
	if sc.transport != nil {
		defer sc.transport.CloseIdleConnections()
	}

	input := s3.DeleteObjectInput{
		BucketFqn: sc.Bucket.Status.FullyQualifiedName,
		ObjectKey: opts.ObjectName,
	}
	if _, err := sc.S3Client.DeleteObject(ctx, input); err != nil {
		return fmt.Errorf("delete object %q from bucket %q: %w", opts.ObjectName, opts.BucketName, err)
	}
	return nil
}

// Get S3 client for certain object storage bucket.
func (s *Storage) getS3ClientOnBucket(ctx context.Context, bucketName string) (*storageClient, error) {
	bucket := &objectv1.Bucket{}
	if err := s.client.Get(ctx, client.ObjectKey{Name: bucketName, Namespace: s.projectID}, bucket); err != nil {
		return nil, fmt.Errorf("get object storage bucket %q: %w", bucketName, err)
	}

	s3Config := s3.Config{
		AccessKeyId:     s.credentials.accessKeyId,
		SecretAccessKey: s.credentials.secretAccessKey,
		S3Certificate:   *s.credentials.certs,
		EndpointUrl:     bucket.Status.Endpoint,
		Region:          bucket.Status.Region,
	}

	tr := &http.Transport{}
	caCertPool := x509.NewCertPool()
	caCertPool.AppendCertsFromPEM(s3Config.S3Certificate)
	tr.TLSClientConfig = &tls.Config{RootCAs: caCertPool}
	s3Config.CustomHttpClient = &http.Client{
		Transport: tr,
		Timeout:   s3TimeoutInSeconds * time.Second,
	}

	s3Client, err := s3.NewGDCS3Client(&s3Config)
	if err != nil {
		return nil, fmt.Errorf("initialize S3 client for bucket %q: %w",
			bucketName, err)
	}

	return &storageClient{
		S3Client:  s3Client,
		Bucket:    bucket,
		transport: tr,
	}, nil
}
