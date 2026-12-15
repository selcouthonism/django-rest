from django.utils import timezone
import logging
from django.db import transaction

from core.domain.interfaces.repositories.user_repository import IUserRepository
from core.domain.interfaces.repositories.refresh_token_repository import IRefreshTokenRepository
from core.domain.interfaces.services.token_service import ITokenService
from core.domain.entities.refresh_token import RefreshToken
from ..exceptions import AuthenticationError

logger = logging.getLogger(__name__)

class RefreshTokenUseCase:
    """RefreshTokenUseCase takes the refresh token, verifies it, fetches the latest user data 
        (to ensure they haven't been deactivated or had roles changed since the last login), 
        and generates a new token pair."""
    
    def __init__(self, user_repo: IUserRepository, refresh_token_repo: IRefreshTokenRepository, token_service: ITokenService):
        self.user_repo = user_repo
        self.refresh_token_repo = refresh_token_repo
        self.token_service = token_service

    def execute(self, refresh_token: str) -> dict:
        if not refresh_token or not refresh_token.strip():
            raise AuthenticationError("Refresh token is required")

        reuse_detected = False
        access_data = None

        refresh_token_hash = self.token_service.hash_refresh_token(refresh_token)

        with transaction.atomic():
            # Read refresh_token entity and validate it
            rt_entity = self.refresh_token_repo.get_by_token_for_update(refresh_token_hash)
            
            if not rt_entity:
                raise AuthenticationError("Invalid refresh token")

            # Detect token reuse.
            # AUTH0 REUSE DETECTION: 
            # If a token is already revoked but someone tries to use it anyway, 
            # it implies the token was stolen. Revoke ALL tokens for this user.
            if rt_entity.is_revoked:
                self.refresh_token_repo.revoke_all_for_user(rt_entity.user_id)
                logger.critical("Refresh token reuse detected for user_id=%s", rt_entity.user_id)

                reuse_detected = True
            
            else:
                # Validate expiration.
                self._validate_expiration(rt_entity)
            
                # Retrieve current user information.
                user = self.user_repo.get_by_id(rt_entity.user_id)
                if not user:
                    logger.warning("Refresh token references missing user_id=%s", rt_entity.user_id)
                    raise AuthenticationError("Invalid refresh token")

                # AUTH0 ROTATION: Issue new token pair, Invalidate old token, and link the old token to the new one for audit purposes.
                # Generate a new refresh token.
                new_token = self.token_service.generate_opaque_refresh_token()
                token_hash = self.token_service.hash_refresh_token(new_token)
                new_rt_entity = RefreshToken.create(user.user_id, token_hash)
                # Persist new token.
                self.refresh_token_repo.save(new_rt_entity)

                # Revoke and link the previous token.
                rt_entity.revoked_at = timezone.now()
                rt_entity.replaced_by_token = new_rt_entity.id
                self.refresh_token_repo.save(rt_entity)

                '''
                new_token = self.token_service.generate_opaque_refresh_token()
                token_hash = self.token_service.hash_refresh_token(new_token)
                new_rt_entity = RefreshToken.create(user.user_id, token_hash)
                new_rt_entity = self.refresh_token_repo.create(new_rt_entity)  # Return saved entity with ID

                self.refresh_token_repo.rotate_token(
                    old_token=rt_entity,
                    new_token=new_rt_entity
                )
                '''

                # Generate new access token
                access_data = self.token_service.generate_access_token(user)
                # Return raw refresh token to the client.
                access_data["refresh_token"] = new_token

        # Must be outside atomic so reuse-triggered revocations commit.
        if reuse_detected:
            raise AuthenticationError("Invalid refresh token")
        
        return access_data
    

    def _validate_expiration(self, rt_entity: RefreshToken) -> None:
        """Validate the expiration of the provided refresh token."""
        if rt_entity.is_expired:
            raise AuthenticationError("Refresh token expired. Please log in again.")
        
    def _validate_refresh_token(self, rt_entity: RefreshToken) -> None:
        """Validate the provided refresh token."""
        if not rt_entity:
            raise AuthenticationError("Invalid refresh token")

    def _revoke_old_token(self, rt_entity: RefreshToken, new_rt_entity: RefreshToken) -> None:
        """Revoke the old refresh token and link it to the new one."""    
        # AUTH0 REUSE DETECTION: 
        # If a token is already revoked but someone tries to use it anyway, 
        # it implies the token was stolen. Revoke ALL tokens for this user.
        if rt_entity.is_revoked:
            self.refresh_token_repo.revoke_all_for_user(rt_entity.user_id)
            # TODO: Log this as a critical security event in a real app!
            raise AuthenticationError("Token reuse detected. Account protected.")

        if rt_entity.is_expired:
            raise AuthenticationError("Refresh token expired. Please log in again.")