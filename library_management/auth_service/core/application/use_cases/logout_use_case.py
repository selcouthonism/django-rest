
from django.db import transaction
from django.utils import timezone

from core.domain.interfaces.repositories.refresh_token_repository import IRefreshTokenRepository
from core.domain.interfaces.services.token_service import ITokenService
from ..exceptions import AuthenticationError

class LogoutUseCase:
    def __init__(self, refresh_repo: IRefreshTokenRepository, token_service: ITokenService):
        self.refresh_repo = refresh_repo
        self.token_service = token_service

    @transaction.atomic
    def execute(self, token_str: str) -> None:
        token_hash = self.token_service.hash_refresh_token(token_str)
        rt_entity = self.refresh_repo.get_by_token_for_update(token_hash)

        if not rt_entity or rt_entity.is_revoked:
            raise AuthenticationError("Invalid credentials")
        
        rt_entity.revoked_at = timezone.now()
        self.refresh_repo.save(rt_entity)