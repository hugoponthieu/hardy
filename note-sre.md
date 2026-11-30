# Deploy hardy
## Note from sylvain

### relay node


- port 4556
- design doc - multiple solution
- get access for gcp 
- surement repo d'infra 

### stand up 

- dns a setup
- iac 

### observabilite 

- no note but deploy also

### Questions ?

How do we manage certificate for secured connection ? 


### Note
- no build docker they have to be done ? 
- build in process or remote cla ? can be both and it will change runtime
- rollout policy 
- kustomize or helm or plain manifest ? 
- observability port ? 4317, no prometheus metrics (not required), no health(must have)
- everything inside kubernetes ? 
- what is the network topology where are tls terminations ? we will use api gateway  
- managed gke or bare metal kube ? this is important to see how they currently do
- terraform ? states ? run inside ci or on pc ?
